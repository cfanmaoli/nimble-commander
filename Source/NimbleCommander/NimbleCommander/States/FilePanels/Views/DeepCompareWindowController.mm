// Copyright (C) 2026 The Das Commander contributors and Nimble Commander-Fork contributors.
// Subject to GNU General Public License version 3.
#include "DeepCompareWindowController.h"
#include "DeepCompareViews.h"
#include "DeepCompareConfirmSheet.h"
#include "../PanelAux.h"
#include <CUI/OverlayScrollView.h>
#include <Base/dispatch_cpp.h>
#include <NimbleCommander/Core/Alert.h>
#include <Operations/Copying.h>
#include <Operations/Deletion.h>
#include <Operations/DirectoryCreation.h>
#include <Panel/DeepFolderComparison.h>
#include <QuartzCore/QuartzCore.h>
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <climits>
#include <cmath>
#include <cstdlib>
#include <deque>
#include <map>
#include <set>
#include <string_view>
#include <sys/stat.h>
#include <tuple>
#include <unistd.h>
#include <unordered_set>
#include <vector>

using namespace nc;
namespace dc = nc::panel::deep_compare;

namespace {

// Persisted NSUserDefaults keys for Folder Sync preferences.
NSString *const kPrefAsymmetric = @"NCFolderSync.asymmetric";
NSString *const kPrefSubdirs = @"NCFolderSync.includeSubfolders";
NSString *const kPrefCompareContents = @"NCFolderSync.compareContents";
NSString *const kPrefIgnoreDate = @"NCFolderSync.ignoreDate";
NSString *const kPrefEmptyDirs = @"NCFolderSync.includeEmptyDirs";
NSString *const kPrefShowToRight = @"NCFolderSync.showToRight";
NSString *const kPrefShowEqual = @"NCFolderSync.showEqual";
NSString *const kPrefShowUnequal = @"NCFolderSync.showUnequal";
NSString *const kPrefShowToLeft = @"NCFolderSync.showToLeft";
NSString *const kPrefShowDuplicates = @"NCFolderSync.showDuplicates";
NSString *const kPrefShowSingles = @"NCFolderSync.showSingles";
NSString *const kPrefLastFilter = @"NCFolderSync.lastFilter";
NSString *const kPrefFilterHistory = @"NCFolderSync.filterHistory";
NSString *const kPrefDirHistory = @"NCFolderSync.dirHistory";

constexpr NSUInteger kMaxDirHistory = 20;
constexpr NSUInteger kMaxFilterHistory = 12;

NSString *const kColLeftName = @"left_name";
NSString *const kColLeftSize = @"left_size";
NSString *const kColLeftDate = @"left_date";
NSString *const kColAction = @"action";
NSString *const kColRightDate = @"right_date";
NSString *const kColRightSize = @"right_size";
NSString *const kColRightName = @"right_name";

using namespace nc::panel::deep_compare_ui;

NSString *ToNS(const std::string &_s)
{
    return [NSString stringWithUTF8StdStringFallback:_s];
}

std::pair<std::string, std::string> SplitParent(const std::string &_relative)
{
    const auto slash = _relative.rfind('/');
    if( slash == std::string::npos )
        return {std::string{}, _relative};
    return {_relative.substr(0, slash), _relative.substr(slash + 1)};
}

std::string AbsoluteDir(const std::string &_base, const std::string &_relative)
{
    std::string path = _base;
    if( path.empty() || path.back() != '/' )
        path += '/';
    if( !_relative.empty() )
        path += _relative + "/";
    return path;
}

std::string AbsoluteItemPath(const std::string &_base, const std::string &_relative_item)
{
    std::string path = _base;
    if( path.empty() || path.back() != '/' )
        path += '/';
    path += _relative_item;
    return path;
}

bool IsSameOrInsideNative(const std::string &_inner, const std::string &_outer)
{
    struct stat outer;
    if( stat(_outer.c_str(), &outer) != 0 )
        return false;
    char buffer[PATH_MAX];
    if( realpath(_inner.c_str(), buffer) == nullptr )
        return false;
    std::string path = buffer;
    while( true ) {
        struct stat st;
        if( stat(path.c_str(), &st) == 0 && st.st_dev == outer.st_dev && st.st_ino == outer.st_ino )
            return true;
        const auto slash = path.rfind('/');
        if( slash == std::string::npos || path == "/" )
            return false;
        path = slash == 0 ? std::string("/") : path.substr(0, slash);
    }
}

bool AreNestedByPath(const std::string &_a, const std::string &_b, bool _case_insensitive)
{
    const auto normalized = [_case_insensitive](const std::string &_path) {
        std::string result = _path;
        if( NSString *s = [NSString stringWithUTF8StdString:_path] ) {
            if( _case_insensitive )
                s = s.lowercaseString;
            if( const char *const utf8 = s.precomposedStringWithCanonicalMapping.UTF8String )
                result = utf8;
        }
        if( result.empty() || result.back() != '/' )
            result += '/';
        return result;
    };
    const std::string a = normalized(_a);
    const std::string b = normalized(_b);
    return a.starts_with(b) || b.starts_with(a);
}

bool AreHostsNested(const VFSHostPtr &_left_host,
                    const std::string &_left_path,
                    const VFSHostPtr &_right_host,
                    const std::string &_right_path)
{
    if( _left_host->IsNativeFS() && _right_host->IsNativeFS() )
        return IsSameOrInsideNative(_left_path, _right_path) || IsSameOrInsideNative(_right_path, _left_path);
    if( _left_host == _right_host )
        return AreNestedByPath(_left_path, _right_path, !_left_host->IsCaseSensitiveAtPath(_left_path));
    return false;
}

std::string NormalizeNativeDirPath(std::string _path)
{
    if( _path.empty() )
        return _path;
    if( _path.front() == '~' ) {
        if( NSString *expanded = [ToNS(_path) stringByExpandingTildeInPath] )
            _path = expanded.UTF8String;
    }
    while( _path.size() > 1 && _path.back() == '/' )
        _path.pop_back();
    if( _path.back() != '/' )
        _path += '/';
    return _path;
}

NSImage *TintedSymbolImage(NSString *_name, CGFloat _size, NSFontWeight _weight, NSColor *_tint)
{
    NSImage *img = [NSImage imageWithSystemSymbolName:_name accessibilityDescription:nil];
    if( !img )
        return nil;
    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:_size weight:_weight];
    if( _tint ) {
        cfg = [cfg
            configurationByApplyingConfiguration:[NSImageSymbolConfiguration configurationWithHierarchicalColor:_tint]];
    }
    img = [img imageWithSymbolConfiguration:cfg];
    [img setTemplate:(_tint == nil)];
    return img;
}

ops::CopyingOptions::ExistBehavior ToExistBehavior(dc::ExistingItemPolicy _policy)
{
    switch( _policy ) {
        case dc::ExistingItemPolicy::Skip:
            return ops::CopyingOptions::ExistBehavior::SkipAll;
        case dc::ExistingItemPolicy::ReplaceIfOlder:
            return ops::CopyingOptions::ExistBehavior::OverwriteOld;
        case dc::ExistingItemPolicy::Overwrite:
            return ops::CopyingOptions::ExistBehavior::OverwriteAll;
        case dc::ExistingItemPolicy::Ask:
            return ops::CopyingOptions::ExistBehavior::Ask;
    }
    return ops::CopyingOptions::ExistBehavior::Ask;
}

std::shared_ptr<const dc::FolderSnapshot> FetchSnapshot(const VFSHostPtr &_host,
                                                        const std::string &_path,
                                                        bool _case_insensitive,
                                                        const VFSCancelChecker &_cancel)
{
    auto listing = _host->FetchDirectoryListing(_path, VFSFlags::F_NoDotDot | VFSFlags::F_ForceRefresh, _cancel);
    return listing ? std::make_shared<const dc::FolderSnapshot>(*listing, _case_insensitive) : nullptr;
}

struct ScanState {
    std::atomic_bool cancelled{false};
    std::atomic<int64_t> last_progress_ms{0};
    std::optional<dc::CopyRootIdentity> left_root;
    std::optional<dc::CopyRootIdentity> right_root;
};

enum class Direction : uint8_t {
    ToRight,
    ToLeft
};

struct PlannedDirCreate {
    Direction direction;
    std::string relative_dir;
    std::vector<size_t> entry_indices;
};

struct PlannedCopy {
    size_t entry_index;
    Direction direction;
    dc::ExistingItemPolicy policy;
    std::string source_dir;
    std::string destination_dir;
    std::string destination_name;
    dc::Side source;
    std::optional<dc::Side> destination;
};

struct PlannedDelete {
    size_t entry_index;
    bool on_left;
    std::string parent_dir;
    dc::Side target;
};

struct SyncJob {
    enum class Kind : uint8_t {
        CreateDir,
        Copy,
        Delete
    };
    Kind kind = Kind::Copy;

    Direction dir_direction = Direction::ToRight;
    std::string dir_relative;
    std::string dir_root;
    std::optional<dc::CopyRootIdentity> dir_root_identity;
    VFSHostPtr dir_host;
    std::vector<size_t> dir_entry_indices;

    std::vector<PlannedCopy> copy_plan;
    std::vector<VFSListingItem> copy_items;
    std::string copy_source;
    std::string copy_source_root;
    std::optional<dc::CopyRootIdentity> copy_source_identity;
    VFSHostPtr copy_source_host;
    std::string copy_destination;
    std::string copy_destination_root;
    std::optional<dc::CopyRootIdentity> copy_destination_identity;
    VFSHostPtr copy_destination_host;
    dc::ExistingItemPolicy copy_policy = dc::ExistingItemPolicy::Ask;

    std::vector<PlannedDelete> delete_plan;
    bool delete_on_left = false;
    bool delete_use_trash = true;
    std::string delete_dir;
    std::string delete_root;
    std::optional<dc::CopyRootIdentity> delete_root_identity;
    VFSHostPtr delete_host;
};

std::expected<std::vector<VFSListingItem>, std::string>
CheckCopyJob(const SyncJob &_job, const dc::FolderSnapshot &_source, const dc::FolderSnapshot &_destination)
{
    std::vector<VFSListingItem> items;
    items.reserve(_job.copy_plan.size());
    for( const PlannedCopy &p : _job.copy_plan ) {
        const auto index = dc::StillAsCompared(_source, p.source, _destination, p.destination, p.destination_name);
        if( !index )
            return std::unexpected(p.source.path);
        items.emplace_back(_source.ListingPtr(), *index);
    }
    return items;
}

std::expected<std::vector<VFSListingItem>, std::string> CheckCopySourcesOnly(const SyncJob &_job,
                                                                             const dc::FolderSnapshot &_source)
{
    std::vector<VFSListingItem> items;
    items.reserve(_job.copy_plan.size());
    for( const PlannedCopy &p : _job.copy_plan ) {
        const auto index = dc::StillAsComparedForDelete(_source, p.source);
        if( !index )
            return std::unexpected(p.source.path);
        items.emplace_back(_source.ListingPtr(), *index);
    }
    return items;
}

std::expected<std::vector<VFSListingItem>, std::string> CheckDeleteJob(const SyncJob &_job,
                                                                       const dc::FolderSnapshot &_folder)
{
    std::vector<VFSListingItem> items;
    items.reserve(_job.delete_plan.size());
    for( const PlannedDelete &p : _job.delete_plan ) {
        const auto index = dc::StillAsComparedForDelete(_folder, p.target);
        if( !index )
            return std::unexpected(p.target.path);
        items.emplace_back(_folder.ListingPtr(), *index);
    }
    return items;
}

size_t PathDepth(const std::string &_rel_dir) noexcept
{
    if( _rel_dir.empty() )
        return 0;
    return 1 + static_cast<size_t>(std::ranges::count(_rel_dir, '/'));
}

bool IsSkippedEntry(const dc::Entry &_entry, dc::SyncAction _action) noexcept
{
    return _action == dc::SyncAction::None &&
           (_entry.difference == dc::Difference::LeftOnly || _entry.difference == dc::Difference::RightOnly ||
            _entry.difference == dc::Difference::LeftNewer || _entry.difference == dc::Difference::RightNewer);
}

NSString *ActionSymbolString(const dc::Entry &_entry, dc::SyncAction _action)
{
    switch( _action ) {
        case dc::SyncAction::CopyToRight:
            return @"→";
        case dc::SyncAction::CopyToLeft:
            return @"←";
        case dc::SyncAction::DeleteRight:
        case dc::SyncAction::DeleteLeft:
        case dc::SyncAction::DeleteBoth:
            return @"×";
        case dc::SyncAction::None:
            switch( _entry.difference ) {
                case dc::Difference::Same:
                    return @"=";
                case dc::Difference::LeftOnly:
                case dc::Difference::RightOnly:
                case dc::Difference::LeftNewer:
                case dc::Difference::RightNewer:
                    return @"·";
                default:
                    return @"≠";
            }
    }
    return @"";
}

NSString *ActionTooltip(const dc::Entry &_entry, dc::SyncAction _action)
{
    switch( _action ) {
        case dc::SyncAction::CopyToRight:
            if( _entry.difference == dc::Difference::RightNewer )
                return NSLocalizedString(@"Copy left to right (overwrites newer file on right)",
                                         "Synchronize Folders: action tooltip");
            return NSLocalizedString(@"Copy left to right", "Synchronize Folders: action tooltip");
        case dc::SyncAction::CopyToLeft:
            if( _entry.difference == dc::Difference::LeftNewer )
                return NSLocalizedString(@"Copy right to left (overwrites newer file on left)",
                                         "Synchronize Folders: action tooltip");
            return NSLocalizedString(@"Copy right to left", "Synchronize Folders: action tooltip");
        case dc::SyncAction::DeleteRight:
            return NSLocalizedString(@"Delete on right", "Synchronize Folders: action tooltip");
        case dc::SyncAction::DeleteLeft:
            return NSLocalizedString(@"Delete on left", "Synchronize Folders: action tooltip");
        case dc::SyncAction::DeleteBoth:
            return NSLocalizedString(@"Delete on both sides", "Synchronize Folders: action tooltip");
        case dc::SyncAction::None:
            switch( _entry.difference ) {
                case dc::Difference::Same:
                    return NSLocalizedString(@"Files are equal", "Synchronize Folders: action tooltip");
                case dc::Difference::SizeDiffers:
                    return NSLocalizedString(@"Different size (click to choose direction)",
                                             "Synchronize Folders: action tooltip");
                case dc::Difference::ContentDiffers:
                    return NSLocalizedString(@"Different content (click to choose direction)",
                                             "Synchronize Folders: action tooltip");
                case dc::Difference::LinkDiffers:
                    return NSLocalizedString(@"Different symlink targets (click to choose direction)",
                                             "Synchronize Folders: action tooltip");
                case dc::Difference::TypeDiffers:
                    return NSLocalizedString(@"Different item kinds (cannot copy automatically)",
                                             "Synchronize Folders: action tooltip");
                case dc::Difference::NameClash:
                    return NSLocalizedString(@"Name clash (case or Unicode conflict)",
                                             "Synchronize Folders: action tooltip");
                case dc::Difference::Unreadable:
                    return !_entry.error.empty()
                               ? ToNS(_entry.error)
                               : NSLocalizedString(@"Unreadable item", "Synchronize Folders: action tooltip");
                default:
                    return NSLocalizedString(@"Skipped (click to restore action)",
                                             "Synchronize Folders: action tooltip");
            }
    }
    return nil;
}

std::pair<NSColor *, NSColor *> ActionBadgeColors(const dc::Entry &_entry, dc::SyncAction _action)
{
    // Returns {glyph_color, pill_fill_color (nil for transparent)}.
    switch( _action ) {
        case dc::SyncAction::CopyToRight:
            return {GreenActionColor(), GreenPillFillColor()};
        case dc::SyncAction::CopyToLeft:
            return {BlueActionColor(), BluePillFillColor()};
        case dc::SyncAction::DeleteRight:
        case dc::SyncAction::DeleteLeft:
        case dc::SyncAction::DeleteBoth:
            return {RedActionColor(), RedPillFillColor()};
        case dc::SyncAction::None:
            if( _entry.difference == dc::Difference::Same || IsSkippedEntry(_entry, _action) )
                return {MutedTextColor(), nil};
            return {AmberConflictColor(), AmberPillFillColor()};
    }
    return {MutedTextColor(), nil};
}

} // namespace

@interface NCDeepCompareWindowController () <NSTableViewDataSource,
                                             NSTableViewDelegate,
                                             NSTextFieldDelegate,
                                             NSComboBoxDelegate,
                                             NCFolderSyncTableDelegate>
@end

@implementation NCDeepCompareWindowController {
    VFSHostPtr m_LeftHost;
    VFSHostPtr m_RightHost;
    std::string m_LeftPath;
    std::string m_RightPath;
    std::vector<std::string> m_SelectedNames;
    bool m_CaseInsensitive;
    bool m_LeftWritable;
    bool m_RightWritable;

    std::vector<dc::Entry> m_Entries;
    std::vector<dc::SyncAction> m_Actions;
    std::vector<dc::DisplayRow> m_DisplayRows;
    dc::DisplaySortColumn m_SortColumn;
    bool m_SortAscending;

    std::shared_ptr<ScanState> m_Scan;
    bool m_HasScanned;
    bool m_OptionsDirty;
    bool m_Scanning;
    bool m_Preparing;
    bool m_SyncRunning;
    int m_PendingOperations;
    std::deque<SyncJob> m_QueuedJobs;
    std::optional<SyncJob> m_ActiveJob;
    std::vector<size_t> m_PendingDeletionsCleanup;
    bool m_ShowScanSummary;
    bool m_Closed;
    NCDeepCompareWindowController *m_KeepAlive;

    // Top path & filter controls (shared MRU history for native paths)
    NSComboBox *m_LeftPathCombo;
    NSButton *m_LeftBrowseBtn;
    NSComboBox *m_FilterCombo;
    NSComboBox *m_RightPathCombo;
    NSButton *m_RightBrowseBtn;

    // Comparison options
    NSButton *m_CompareBtn;
    NSButton *m_AsymmetricCheck;
    NSButton *m_SubdirsCheck;
    NSButton *m_EmptyDirsCheck;
    NSButton *m_CompareContentsCheck;
    NSButton *m_IgnoreDateCheck;
    NSButton *m_OnlySelectedCheck;

    // Instant display filter pills (neutral elevated card style)
    NCFolderSyncFilterPillButton *m_FilterToRightBtn;
    NCFolderSyncFilterPillButton *m_FilterEqualBtn;
    NCFolderSyncFilterPillButton *m_FilterUnequalBtn;
    NCFolderSyncFilterPillButton *m_FilterToLeftBtn;
    NCFolderSyncFilterPillButton *m_FilterDuplicatesBtn;
    NCFolderSyncFilterPillButton *m_FilterSinglesBtn;

    // Primary action buttons
    NSButton *m_SyncBtn;
    NSButton *m_CloseBtn;

    // Main table & bottom status
    NCFolderSyncTableView *m_Table;
    NSProgressIndicator *m_Spinner;
    NSTextField *m_StatusLeft;
    NSTextField *m_StatusRight;
    NSDateFormatter *m_DateFormatter;
    NSByteCountFormatter *m_SizeFormatter;
    NSNumberFormatter *m_DecimalNumberFormatter;

    NCFolderSyncConfirmSheet *m_ConfirmSheet;
}

@synthesize enqueueOperation;
@synthesize revealInPanel;
@synthesize viewFile;

- (instancetype)initWithLeftHost:(VFSHostPtr)_left_host
                        leftPath:(std::string)_left_path
                       rightHost:(VFSHostPtr)_right_host
                       rightPath:(std::string)_right_path
                   selectedNames:(std::vector<std::string>)_selected_names
{
    NSWindow *const window =
        [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1120, 660)
                                    styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                              NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable
                                      backing:NSBackingStoreBuffered
                                        defer:true];
    window.minSize = NSMakeSize(980, 480);
    window.releasedWhenClosed = false;
    window.title = NSLocalizedString(@"Synchronize Folders", "Synchronize Folders: window title");
    self = [super initWithWindow:window];
    if( !self )
        return nil;
    window.delegate = self;
    m_LeftHost = std::move(_left_host);
    m_RightHost = std::move(_right_host);
    m_LeftPath = std::move(_left_path);
    m_RightPath = std::move(_right_path);
    m_SelectedNames = std::move(_selected_names);
    [self refreshHostCapabilities];

    m_SortColumn = dc::DisplaySortColumn::LeftName;
    m_SortAscending = true;
    m_HasScanned = false;
    m_OptionsDirty = false;
    m_Scanning = false;
    m_Preparing = false;
    m_SyncRunning = false;
    m_PendingOperations = 0;
    m_ShowScanSummary = false;
    m_Closed = false;

    m_DateFormatter = [[NSDateFormatter alloc] init];
    m_DateFormatter.dateFormat = @"yy/MM/dd HH:mm:ss";
    m_SizeFormatter = [[NSByteCountFormatter alloc] init];
    m_SizeFormatter.countStyle = NSByteCountFormatterCountStyleFile;
    m_DecimalNumberFormatter = [[NSNumberFormatter alloc] init];
    m_DecimalNumberFormatter.numberStyle = NSNumberFormatterDecimalStyle;

    [self buildInterface];
    [self loadPersistedOptions];
    [self populateDirectoryHistoryCombos];
    [self updateFilterIconsForMode];
    [self updateStatusAndControls];
    return self;
}

- (void)dealloc
{
    if( m_Scan )
        m_Scan->cancelled = true;
}

- (void)refreshHostCapabilities
{
    m_CaseInsensitive =
        !m_LeftHost->IsCaseSensitiveAtPath(m_LeftPath) || !m_RightHost->IsCaseSensitiveAtPath(m_RightPath);
    m_LeftWritable = m_LeftHost->IsWritable();
    m_RightWritable = m_RightHost->IsWritable();
}

#pragma mark - Preferences & History Persistence

- (void)loadPersistedOptions
{
    NSUserDefaults *const ud = NSUserDefaults.standardUserDefaults;
    const auto read_bool = [&](NSString *_key, bool _default_val) -> bool {
        return [ud objectForKey:_key] != nil ? [ud boolForKey:_key] : _default_val;
    };

    m_AsymmetricCheck.state =
        (m_RightWritable && read_bool(kPrefAsymmetric, false)) ? NSControlStateValueOn : NSControlStateValueOff;
    m_SubdirsCheck.state = read_bool(kPrefSubdirs, true) ? NSControlStateValueOn : NSControlStateValueOff;
    m_CompareContentsCheck.state =
        read_bool(kPrefCompareContents, false) ? NSControlStateValueOn : NSControlStateValueOff;
    m_IgnoreDateCheck.state = read_bool(kPrefIgnoreDate, false) ? NSControlStateValueOn : NSControlStateValueOff;
    m_EmptyDirsCheck.state = read_bool(kPrefEmptyDirs, false) ? NSControlStateValueOn : NSControlStateValueOff;
    m_OnlySelectedCheck.state = !m_SelectedNames.empty() ? NSControlStateValueOn : NSControlStateValueOff;

    m_FilterToRightBtn.state = read_bool(kPrefShowToRight, true) ? NSControlStateValueOn : NSControlStateValueOff;
    m_FilterEqualBtn.state = read_bool(kPrefShowEqual, true) ? NSControlStateValueOn : NSControlStateValueOff;
    m_FilterUnequalBtn.state = read_bool(kPrefShowUnequal, true) ? NSControlStateValueOn : NSControlStateValueOff;
    m_FilterToLeftBtn.state = read_bool(kPrefShowToLeft, true) ? NSControlStateValueOn : NSControlStateValueOff;
    m_FilterDuplicatesBtn.state = read_bool(kPrefShowDuplicates, true) ? NSControlStateValueOn : NSControlStateValueOff;
    m_FilterSinglesBtn.state = read_bool(kPrefShowSingles, true) ? NSControlStateValueOn : NSControlStateValueOff;

    [self populateFilterPresets];
    NSString *const last_filter = [ud stringForKey:kPrefLastFilter];
    m_FilterCombo.stringValue = last_filter.length > 0 ? last_filter : @"*";
}

- (void)savePersistedOptions
{
    NSUserDefaults *const ud = NSUserDefaults.standardUserDefaults;
    if( m_RightWritable )
        [ud setBool:(m_AsymmetricCheck.state == NSControlStateValueOn) forKey:kPrefAsymmetric];
    [ud setBool:(m_SubdirsCheck.state == NSControlStateValueOn) forKey:kPrefSubdirs];
    [ud setBool:(m_CompareContentsCheck.state == NSControlStateValueOn) forKey:kPrefCompareContents];
    [ud setBool:(m_IgnoreDateCheck.state == NSControlStateValueOn) forKey:kPrefIgnoreDate];
    [ud setBool:(m_EmptyDirsCheck.state == NSControlStateValueOn) forKey:kPrefEmptyDirs];

    [ud setBool:(m_FilterToRightBtn.state == NSControlStateValueOn) forKey:kPrefShowToRight];
    [ud setBool:(m_FilterEqualBtn.state == NSControlStateValueOn) forKey:kPrefShowEqual];
    [ud setBool:(m_FilterUnequalBtn.state == NSControlStateValueOn) forKey:kPrefShowUnequal];
    [ud setBool:(m_FilterToLeftBtn.state == NSControlStateValueOn) forKey:kPrefShowToLeft];
    [ud setBool:(m_FilterDuplicatesBtn.state == NSControlStateValueOn) forKey:kPrefShowDuplicates];
    [ud setBool:(m_FilterSinglesBtn.state == NSControlStateValueOn) forKey:kPrefShowSingles];

    NSString *const filter =
        [m_FilterCombo.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *const normalized = filter.length > 0 ? filter : @"*";
    [ud setObject:normalized forKey:kPrefLastFilter];

    NSMutableArray<NSString *> *history =
        [[ud stringArrayForKey:kPrefFilterHistory] mutableCopy] ?: [NSMutableArray array];
    [history removeObject:normalized];
    [history insertObject:normalized atIndex:0];
    if( history.count > kMaxFilterHistory )
        [history removeObjectsInRange:NSMakeRange(kMaxFilterHistory, history.count - kMaxFilterHistory)];
    [ud setObject:history forKey:kPrefFilterHistory];
    [self populateFilterPresets];
}

- (void)recordCurrentDirectoriesInHistory
{
    NSUserDefaults *const ud = NSUserDefaults.standardUserDefaults;
    NSMutableArray<NSString *> *history =
        [[ud stringArrayForKey:kPrefDirHistory] mutableCopy] ?: [NSMutableArray array];

    const auto record_one = [&](const VFSHostPtr &_host, const std::string &_path) {
        if( !_host->IsNativeFS() || _path.empty() )
            return;
        NSString *const normalized = ToNS(NormalizeNativeDirPath(_path));
        if( normalized.length == 0 )
            return;
        [history removeObject:normalized];
        [history insertObject:normalized atIndex:0];
    };

    // Insert right first so left sits at index 0, right at index 1.
    record_one(m_RightHost, m_RightPath);
    record_one(m_LeftHost, m_LeftPath);

    if( history.count > kMaxDirHistory )
        [history removeObjectsInRange:NSMakeRange(kMaxDirHistory, history.count - kMaxDirHistory)];
    [ud setObject:history forKey:kPrefDirHistory];
    [self populateDirectoryHistoryCombos];
}

- (void)populateDirectoryHistoryCombos
{
    NSArray<NSString *> *const saved = [NSUserDefaults.standardUserDefaults stringArrayForKey:kPrefDirHistory];
    NSMutableArray<NSString *> *shared = [NSMutableArray array];

    const auto add_unique = [&](NSString *_s) {
        if( _s.length > 0 && ![shared containsObject:_s] )
            [shared addObject:_s];
    };
    if( m_LeftHost->IsNativeFS() )
        add_unique(ToNS(NormalizeNativeDirPath(m_LeftPath)));
    if( m_RightHost->IsNativeFS() )
        add_unique(ToNS(NormalizeNativeDirPath(m_RightPath)));
    for( NSString *entry in saved )
        add_unique(entry);

    const auto apply_to_combo = [&](NSComboBox *_combo, const VFSHostPtr &_host, const std::string &_path) {
        NSString *const display =
            ToNS(_host->IsNativeFS() ? NormalizeNativeDirPath(_path) : _host->MakePathVerbose(_path));
        [_combo removeAllItems];
        if( _host->IsNativeFS() )
            [_combo addItemsWithObjectValues:shared];
        _combo.stringValue = display;
        _combo.toolTip = display;
    };

    apply_to_combo(m_LeftPathCombo, m_LeftHost, m_LeftPath);
    apply_to_combo(m_RightPathCombo, m_RightHost, m_RightPath);
}

- (void)populateFilterPresets
{
    NSString *const current = m_FilterCombo.stringValue;
    [m_FilterCombo removeAllItems];
    NSArray<NSString *> *const builtins = @[
        @"*",
        @"* | .DS_Store; ._*",
        @"* | .git/; .DS_Store; node_modules/",
        @"*.jpg; *.jpeg; *.png; *.heic; *.mp4",
    ];
    NSMutableArray<NSString *> *items = [NSMutableArray array];
    NSArray<NSString *> *const history = [NSUserDefaults.standardUserDefaults stringArrayForKey:kPrefFilterHistory];
    for( NSString *h in history )
        if( h.length > 0 && ![items containsObject:h] )
            [items addObject:h];
    for( NSString *b in builtins )
        if( ![items containsObject:b] )
            [items addObject:b];
    [m_FilterCombo addItemsWithObjectValues:items];
    if( current.length > 0 )
        m_FilterCombo.stringValue = current;
}

#pragma mark - Interface

- (NSButton *)makePushButton:(NSString *)_title action:(SEL)_action
{
    NSButton *const b = [NSButton buttonWithTitle:_title target:self action:_action];
    b.translatesAutoresizingMaskIntoConstraints = false;
    b.bezelStyle = NSBezelStylePush;
    return b;
}

- (NSButton *)makeCheckbox:(NSString *)_title action:(SEL)_action
{
    NSButton *const b = [NSButton checkboxWithTitle:_title target:self action:_action];
    b.translatesAutoresizingMaskIntoConstraints = false;
    b.font = [NSFont systemFontOfSize:12];
    return b;
}

- (NSComboBox *)makePathComboEditable:(bool)_editable
{
    NSComboBox *const cb = [[NSComboBox alloc] initWithFrame:NSZeroRect];
    cb.translatesAutoresizingMaskIntoConstraints = false;
    cb.font = [NSFont systemFontOfSize:12.5];
    cb.usesDataSource = false;
    cb.completes = false;
    cb.editable = _editable;
    cb.selectable = true;
    cb.buttonBordered = true;
    cb.numberOfVisibleItems = 12;
    cb.delegate = self;
    [cb setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                 forOrientation:NSLayoutConstraintOrientationHorizontal];
    return cb;
}

- (NSButton *)makeBrowseButton:(SEL)_action tooltip:(NSString *)_tooltip
{
    NSButton *const b = [[NSButton alloc] initWithFrame:NSZeroRect];
    b.translatesAutoresizingMaskIntoConstraints = false;
    b.bezelStyle = NSBezelStylePush;
    b.controlSize = NSControlSizeRegular;
    b.title = @"";
    b.imagePosition = NSImageOnly;
    b.image = TintedSymbolImage(@"folder", 12.5, NSFontWeightRegular, nil);
    b.toolTip = _tooltip;
    b.target = self;
    b.action = _action;
    [b.widthAnchor constraintEqualToConstant:30].active = true;
    return b;
}

- (NCFolderSyncFilterPillButton *)makeIconFilterPillWithTooltip:(NSString *)_tooltip action:(SEL)_action
{
    NCFolderSyncFilterPillButton *const b = [[NCFolderSyncFilterPillButton alloc] initWithFrame:NSZeroRect];
    b.translatesAutoresizingMaskIntoConstraints = false;
    b.imagePosition = NSImageOnly;
    b.title = @"";
    b.toolTip = _tooltip;
    b.target = self;
    b.action = _action;
    [b.widthAnchor constraintEqualToConstant:30].active = true;
    [b.heightAnchor constraintEqualToConstant:26].active = true;
    return b;
}

- (NCFolderSyncFilterPillButton *)makeTextFilterPill:(NSString *)_title tooltip:(NSString *)_tooltip action:(SEL)_action
{
    NCFolderSyncFilterPillButton *const b = [[NCFolderSyncFilterPillButton alloc] initWithFrame:NSZeroRect];
    b.translatesAutoresizingMaskIntoConstraints = false;
    b.imagePosition = NSNoImage;
    b.title = _title;
    b.toolTip = _tooltip;
    b.target = self;
    b.action = _action;
    [b.widthAnchor constraintGreaterThanOrEqualToConstant:68].active = true;
    [b.heightAnchor constraintEqualToConstant:26].active = true;
    return b;
}

- (NCFolderSyncSurfaceView *)makePillTrayWithViews:(NSArray<NSView *> *)_views
{
    NCFolderSyncSurfaceView *const tray = [[NCFolderSyncSurfaceView alloc] initWithFrame:NSZeroRect];
    tray.translatesAutoresizingMaskIntoConstraints = false;
    tray.fillColor = TrayBackgroundColor();
    tray.strokeColor = HairlineDividerColor();
    tray.cornerRadiusValue = 8.0;

    NSStackView *const inner = [NSStackView stackViewWithViews:_views];
    inner.translatesAutoresizingMaskIntoConstraints = false;
    inner.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    inner.spacing = 2;
    [tray addSubview:inner];
    [NSLayoutConstraint activateConstraints:@[
        [inner.topAnchor constraintEqualToAnchor:tray.topAnchor constant:3],
        [inner.bottomAnchor constraintEqualToAnchor:tray.bottomAnchor constant:-3],
        [inner.leadingAnchor constraintEqualToAnchor:tray.leadingAnchor constant:3],
        [inner.trailingAnchor constraintEqualToAnchor:tray.trailingAnchor constant:-3],
    ]];
    return tray;
}

- (void)addColumn:(NSString *)_identifier
            title:(NSString *)_title
            width:(CGFloat)_width
         minWidth:(CGFloat)_min_width
         maxWidth:(CGFloat)_max_width
        alignment:(NSTextAlignment)_alignment
         sortable:(bool)_sortable
{
    NSTableColumn *const col = [[NSTableColumn alloc] initWithIdentifier:_identifier];
    col.title = _title;
    col.width = _width;
    col.minWidth = _min_width;
    if( _max_width > 0 )
        col.maxWidth = _max_width;
    col.headerCell.alignment = _alignment;
    if( _sortable )
        col.sortDescriptorPrototype = [NSSortDescriptor sortDescriptorWithKey:_identifier ascending:true];
    [m_Table addTableColumn:col];
}

- (void)buildInterface
{
    NCFolderSyncSurfaceView *const canvas =
        [[NCFolderSyncSurfaceView alloc] initWithFrame:self.window.contentView.bounds];
    canvas.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    canvas.fillColor = CanvasBackgroundColor();
    self.window.contentView = canvas;

    // --- Top Control Card ---
    NCFolderSyncSurfaceView *const top_card = [[NCFolderSyncSurfaceView alloc] initWithFrame:NSZeroRect];
    top_card.translatesAutoresizingMaskIntoConstraints = false;
    top_card.fillColor = CardBackgroundColor();
    top_card.strokeColor = CardBorderColor();
    top_card.cornerRadiusValue = 10.0;

    // Row 1 inside top card: Left Path Combo | Filter Combo | Right Path Combo
    m_LeftPathCombo = [self makePathComboEditable:m_LeftHost->IsNativeFS()];
    m_LeftBrowseBtn = [self makeBrowseButton:@selector(onBrowseLeft:)
                                     tooltip:NSLocalizedString(@"Choose Left Folder…", "Synchronize Folders: tooltip")];
    m_LeftBrowseBtn.enabled = m_LeftHost->IsNativeFS();

    m_FilterCombo = [[NSComboBox alloc] initWithFrame:NSZeroRect];
    m_FilterCombo.translatesAutoresizingMaskIntoConstraints = false;
    m_FilterCombo.font = [NSFont systemFontOfSize:12];
    m_FilterCombo.usesDataSource = false;
    m_FilterCombo.completes = false;
    m_FilterCombo.delegate = self;
    m_FilterCombo.placeholderString = @"*";
    m_FilterCombo.toolTip = NSLocalizedString(@"Wildcard filter (e.g. *.jpg;*.png | .DS_Store;node_modules/)",
                                              "Synchronize Folders: filter tooltip");
    [m_FilterCombo.widthAnchor constraintEqualToConstant:232].active = true;

    m_RightPathCombo = [self makePathComboEditable:m_RightHost->IsNativeFS()];
    m_RightBrowseBtn =
        [self makeBrowseButton:@selector(onBrowseRight:)
                       tooltip:NSLocalizedString(@"Choose Right Folder…", "Synchronize Folders: tooltip")];
    m_RightBrowseBtn.enabled = m_RightHost->IsNativeFS();

    NCFolderSyncSurfaceView *const h_divider = [[NCFolderSyncSurfaceView alloc] initWithFrame:NSZeroRect];
    h_divider.translatesAutoresizingMaskIntoConstraints = false;
    h_divider.fillColor = HairlineDividerColor();
    [h_divider.heightAnchor constraintEqualToConstant:1].active = true;

    // Row 2 inside top card: Compare + 2x3 Options | Show Pill Trays | Synchronize + Close
    m_CompareBtn = [self makePushButton:NSLocalizedString(@"Compare", "Synchronize Folders: button")
                                 action:@selector(onCompareOrStop:)];
    [m_CompareBtn.widthAnchor constraintGreaterThanOrEqualToConstant:84].active = true;

    m_AsymmetricCheck = [self makeCheckbox:NSLocalizedString(@"Asymmetric", "Synchronize Folders: option")
                                    action:@selector(onAsymmetricChanged:)];
    m_AsymmetricCheck.toolTip =
        NSLocalizedString(@"Mirror left to right: files missing on left will be marked for deletion on right.",
                          "Synchronize Folders: option tooltip");
    m_SubdirsCheck = [self makeCheckbox:NSLocalizedString(@"Subdirs", "Synchronize Folders: option")
                                 action:@selector(onScanOptionChanged:)];
    m_EmptyDirsCheck = [self makeCheckbox:NSLocalizedString(@"Empty directories", "Synchronize Folders: option")
                                   action:@selector(onScanOptionChanged:)];
    m_CompareContentsCheck = [self makeCheckbox:NSLocalizedString(@"By content", "Synchronize Folders: option")
                                         action:@selector(onScanOptionChanged:)];
    m_IgnoreDateCheck = [self makeCheckbox:NSLocalizedString(@"Ignore date", "Synchronize Folders: option")
                                    action:@selector(onScanOptionChanged:)];
    m_OnlySelectedCheck = [self makeCheckbox:NSLocalizedString(@"Only selected", "Synchronize Folders: option")
                                      action:@selector(onScanOptionChanged:)];
    m_OnlySelectedCheck.toolTip =
        NSLocalizedString(@"Compare only items selected in the main panels.", "Synchronize Folders: option tooltip");

    NSStackView *const opts_row1 =
        [NSStackView stackViewWithViews:@[m_AsymmetricCheck, m_SubdirsCheck, m_CompareContentsCheck]];
    opts_row1.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    opts_row1.spacing = 10;

    NSStackView *const opts_row2 =
        [NSStackView stackViewWithViews:@[m_EmptyDirsCheck, m_IgnoreDateCheck, m_OnlySelectedCheck]];
    opts_row2.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    opts_row2.spacing = 10;

    NSStackView *const opts_grid = [NSStackView stackViewWithViews:@[opts_row1, opts_row2]];
    opts_grid.orientation = NSUserInterfaceLayoutOrientationVertical;
    opts_grid.alignment = NSLayoutAttributeLeading;
    opts_grid.spacing = 5;

    NSStackView *const left_controls = [NSStackView stackViewWithViews:@[m_CompareBtn, opts_grid]];
    left_controls.translatesAutoresizingMaskIntoConstraints = false;
    left_controls.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    left_controls.alignment = NSLayoutAttributeCenterY;
    left_controls.spacing = 14;

    // Show Filters (neutral segmented trays)
    NSTextField *const show_label =
        [NSTextField labelWithString:NSLocalizedString(@"Show:", "Synchronize Folders: filter section label")];
    show_label.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    show_label.textColor = SecondaryTextColor();

    m_FilterToRightBtn =
        [self makeIconFilterPillWithTooltip:NSLocalizedString(@"Show files to copy from left to right (→)",
                                                              "Synchronize Folders: filter tooltip")
                                     action:@selector(onDisplayFilterChanged:)];
    m_FilterEqualBtn = [self
        makeIconFilterPillWithTooltip:NSLocalizedString(@"Show equal files (=)", "Synchronize Folders: filter tooltip")
                               action:@selector(onDisplayFilterChanged:)];
    m_FilterUnequalBtn = [self makeIconFilterPillWithTooltip:NSLocalizedString(@"Show unequal / conflicting files (≠)",
                                                                               "Synchronize Folders: filter tooltip")
                                                      action:@selector(onDisplayFilterChanged:)];
    m_FilterToLeftBtn =
        [self makeIconFilterPillWithTooltip:NSLocalizedString(@"Show files to copy from right to left (←)",
                                                              "Synchronize Folders: filter tooltip")
                                     action:@selector(onDisplayFilterChanged:)];
    m_FilterDuplicatesBtn = [self
        makeTextFilterPill:NSLocalizedString(@"Duplicates", "Synchronize Folders: filter button")
                   tooltip:NSLocalizedString(@"Show files present on both sides", "Synchronize Folders: filter tooltip")
                    action:@selector(onDisplayFilterChanged:)];
    m_FilterSinglesBtn = [self makeTextFilterPill:NSLocalizedString(@"Singles", "Synchronize Folders: filter button")
                                          tooltip:NSLocalizedString(@"Show files present on one side only",
                                                                    "Synchronize Folders: filter tooltip")
                                           action:@selector(onDisplayFilterChanged:)];

    NCFolderSyncSurfaceView *const dir_tray =
        [self makePillTrayWithViews:@[m_FilterToRightBtn, m_FilterEqualBtn, m_FilterUnequalBtn, m_FilterToLeftBtn]];
    NCFolderSyncSurfaceView *const set_tray = [self makePillTrayWithViews:@[m_FilterDuplicatesBtn, m_FilterSinglesBtn]];

    NSStackView *const center_controls = [NSStackView stackViewWithViews:@[show_label, dir_tray, set_tray]];
    center_controls.translatesAutoresizingMaskIntoConstraints = false;
    center_controls.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    center_controls.alignment = NSLayoutAttributeCenterY;
    center_controls.spacing = 8;

    // Right Actions
    m_SyncBtn = [self makePushButton:NSLocalizedString(@"Synchronize…", "Synchronize Folders: button")
                              action:@selector(onSynchronize:)];
    m_SyncBtn.bezelColor = NSColor.controlAccentColor;
    [m_SyncBtn.widthAnchor constraintGreaterThanOrEqualToConstant:92].active = true;

    m_CloseBtn = [self makePushButton:NSLocalizedString(@"Close", "Synchronize Folders: button")
                               action:@selector(onClose:)];
    m_CloseBtn.keyEquivalent = @"\e";
    [m_CloseBtn.widthAnchor constraintGreaterThanOrEqualToConstant:68].active = true;

    NSStackView *const right_controls = [NSStackView stackViewWithViews:@[m_SyncBtn, m_CloseBtn]];
    right_controls.translatesAutoresizingMaskIntoConstraints = false;
    right_controls.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    right_controls.alignment = NSLayoutAttributeCenterY;
    right_controls.spacing = 8;

    for( NSView *v in @[
             m_LeftPathCombo,
             m_LeftBrowseBtn,
             m_FilterCombo,
             m_RightPathCombo,
             m_RightBrowseBtn,
             h_divider,
             left_controls,
             center_controls,
             right_controls,
         ] )
        [top_card addSubview:v];

    [NSLayoutConstraint activateConstraints:@[
        // Row 1 inside top_card
        [m_LeftPathCombo.topAnchor constraintEqualToAnchor:top_card.topAnchor constant:12],
        [m_LeftPathCombo.leadingAnchor constraintEqualToAnchor:top_card.leadingAnchor constant:14],
        [m_LeftBrowseBtn.leadingAnchor constraintEqualToAnchor:m_LeftPathCombo.trailingAnchor constant:6],
        [m_LeftBrowseBtn.centerYAnchor constraintEqualToAnchor:m_LeftPathCombo.centerYAnchor],
        [m_FilterCombo.leadingAnchor constraintEqualToAnchor:m_LeftBrowseBtn.trailingAnchor constant:10],
        [m_FilterCombo.centerYAnchor constraintEqualToAnchor:m_LeftPathCombo.centerYAnchor],
        [m_RightPathCombo.leadingAnchor constraintEqualToAnchor:m_FilterCombo.trailingAnchor constant:10],
        [m_RightPathCombo.centerYAnchor constraintEqualToAnchor:m_LeftPathCombo.centerYAnchor],
        [m_RightBrowseBtn.leadingAnchor constraintEqualToAnchor:m_RightPathCombo.trailingAnchor constant:6],
        [m_RightBrowseBtn.trailingAnchor constraintEqualToAnchor:top_card.trailingAnchor constant:-14],
        [m_RightBrowseBtn.centerYAnchor constraintEqualToAnchor:m_LeftPathCombo.centerYAnchor],
        [m_LeftPathCombo.widthAnchor constraintEqualToAnchor:m_RightPathCombo.widthAnchor],

        // Divider
        [h_divider.topAnchor constraintEqualToAnchor:m_LeftPathCombo.bottomAnchor constant:11],
        [h_divider.leadingAnchor constraintEqualToAnchor:top_card.leadingAnchor constant:14],
        [h_divider.trailingAnchor constraintEqualToAnchor:top_card.trailingAnchor constant:-14],

        // Row 2 inside top_card
        [left_controls.topAnchor constraintEqualToAnchor:h_divider.bottomAnchor constant:10],
        [left_controls.bottomAnchor constraintEqualToAnchor:top_card.bottomAnchor constant:-12],
        [left_controls.leadingAnchor constraintEqualToAnchor:top_card.leadingAnchor constant:14],

        [center_controls.centerYAnchor constraintEqualToAnchor:left_controls.centerYAnchor],
        [center_controls.leadingAnchor constraintGreaterThanOrEqualToAnchor:left_controls.trailingAnchor constant:14],

        [right_controls.centerYAnchor constraintEqualToAnchor:left_controls.centerYAnchor],
        [right_controls.leadingAnchor constraintGreaterThanOrEqualToAnchor:center_controls.trailingAnchor constant:14],
        [right_controls.trailingAnchor constraintEqualToAnchor:top_card.trailingAnchor constant:-14],
    ]];

    // --- Main 7-Column Mirror Table inside Rounded Card ---
    NCFolderSyncSurfaceView *const table_card = [[NCFolderSyncSurfaceView alloc] initWithFrame:NSZeroRect];
    table_card.translatesAutoresizingMaskIntoConstraints = false;
    table_card.fillColor = CardBackgroundColor();
    table_card.strokeColor = CardBorderColor();
    table_card.cornerRadiusValue = 10.0;

    m_Table = [[NCFolderSyncTableView alloc] initWithFrame:NSZeroRect];
    m_Table.syncDelegate = self;
    m_Table.allowsMultipleSelection = true;
    m_Table.usesAlternatingRowBackgroundColors = true;
    m_Table.backgroundColor = CardBackgroundColor();
    m_Table.gridStyleMask = NSTableViewSolidVerticalGridLineMask;
    m_Table.gridColor = HairlineDividerColor();
    m_Table.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
    m_Table.rowHeight = 25;
    m_Table.intercellSpacing = NSMakeSize(8, 0);
    m_Table.dataSource = self;
    m_Table.delegate = self;
    m_Table.target = self;
    m_Table.action = @selector(onTableSingleClick:);
    m_Table.doubleAction = @selector(onTableDoubleClick:);
    m_Table.accessibilityLabel = NSLocalizedString(@"Synchronize Folders", "Synchronize Folders: table");

    [self addColumn:kColLeftName
              title:NSLocalizedString(@"Name", "Synchronize Folders: column")
              width:236
           minWidth:110
           maxWidth:0
          alignment:NSTextAlignmentLeft
           sortable:true];
    [self addColumn:kColLeftSize
              title:NSLocalizedString(@"Size", "Synchronize Folders: column")
              width:88
           minWidth:64
           maxWidth:140
          alignment:NSTextAlignmentRight
           sortable:true];
    [self addColumn:kColLeftDate
              title:NSLocalizedString(@"Date", "Synchronize Folders: column")
              width:124
           minWidth:98
           maxWidth:160
          alignment:NSTextAlignmentLeft
           sortable:true];
    [self addColumn:kColAction
              title:@"<=>"
              width:52
           minWidth:52
           maxWidth:52
          alignment:NSTextAlignmentCenter
           sortable:true];
    [self addColumn:kColRightDate
              title:NSLocalizedString(@"Date", "Synchronize Folders: column")
              width:124
           minWidth:98
           maxWidth:160
          alignment:NSTextAlignmentLeft
           sortable:true];
    [self addColumn:kColRightSize
              title:NSLocalizedString(@"Size", "Synchronize Folders: column")
              width:88
           minWidth:64
           maxWidth:140
          alignment:NSTextAlignmentRight
           sortable:true];
    [self addColumn:kColRightName
              title:NSLocalizedString(@"Name", "Synchronize Folders: column")
              width:236
           minWidth:110
           maxWidth:0
          alignment:NSTextAlignmentLeft
           sortable:true];

    NSScrollView *const scroll = [[NCOverlayScrollView alloc] initWithFrame:NSZeroRect];
    scroll.translatesAutoresizingMaskIntoConstraints = false;
    scroll.documentView = m_Table;
    scroll.hasVerticalScroller = true;
    scroll.hasHorizontalScroller = true;
    scroll.autohidesScrollers = true;
    scroll.borderType = NSNoBorder;
    scroll.drawsBackground = true;
    scroll.backgroundColor = CardBackgroundColor();

    [table_card addSubview:scroll];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:table_card.topAnchor constant:1],
        [scroll.bottomAnchor constraintEqualToAnchor:table_card.bottomAnchor constant:-1],
        [scroll.leadingAnchor constraintEqualToAnchor:table_card.leadingAnchor constant:1],
        [scroll.trailingAnchor constraintEqualToAnchor:table_card.trailingAnchor constant:-1],
    ]];

    // --- Bottom Status Bar ---
    m_Spinner = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    m_Spinner.translatesAutoresizingMaskIntoConstraints = false;
    m_Spinner.style = NSProgressIndicatorStyleSpinning;
    m_Spinner.controlSize = NSControlSizeSmall;
    m_Spinner.displayedWhenStopped = false;

    m_StatusLeft = [NSTextField labelWithString:@""];
    m_StatusLeft.translatesAutoresizingMaskIntoConstraints = false;
    m_StatusLeft.font = [NSFont systemFontOfSize:12];
    m_StatusLeft.textColor = SecondaryTextColor();
    m_StatusLeft.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [m_StatusLeft setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                           forOrientation:NSLayoutConstraintOrientationHorizontal];

    m_StatusRight = [NSTextField labelWithString:@""];
    m_StatusRight.translatesAutoresizingMaskIntoConstraints = false;
    m_StatusRight.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
    m_StatusRight.textColor = PrimaryTextColor();
    m_StatusRight.alignment = NSTextAlignmentRight;
    [m_StatusRight setContentHuggingPriority:NSLayoutPriorityRequired
                              forOrientation:NSLayoutConstraintOrientationHorizontal];

    for( NSView *v in @[top_card, table_card, m_Spinner, m_StatusLeft, m_StatusRight] )
        [canvas addSubview:v];

    [NSLayoutConstraint activateConstraints:@[
        [top_card.topAnchor constraintEqualToAnchor:canvas.topAnchor constant:14],
        [top_card.leadingAnchor constraintEqualToAnchor:canvas.leadingAnchor constant:16],
        [top_card.trailingAnchor constraintEqualToAnchor:canvas.trailingAnchor constant:-16],

        [table_card.topAnchor constraintEqualToAnchor:top_card.bottomAnchor constant:12],
        [table_card.leadingAnchor constraintEqualToAnchor:canvas.leadingAnchor constant:16],
        [table_card.trailingAnchor constraintEqualToAnchor:canvas.trailingAnchor constant:-16],

        [m_StatusLeft.topAnchor constraintEqualToAnchor:table_card.bottomAnchor constant:9],
        [m_StatusLeft.bottomAnchor constraintEqualToAnchor:canvas.bottomAnchor constant:-11],
        [m_Spinner.leadingAnchor constraintEqualToAnchor:canvas.leadingAnchor constant:18],
        [m_Spinner.centerYAnchor constraintEqualToAnchor:m_StatusLeft.centerYAnchor],
        [m_StatusLeft.leadingAnchor constraintEqualToAnchor:m_Spinner.trailingAnchor constant:6],
        [m_StatusRight.leadingAnchor constraintGreaterThanOrEqualToAnchor:m_StatusLeft.trailingAnchor constant:12],
        [m_StatusRight.trailingAnchor constraintEqualToAnchor:canvas.trailingAnchor constant:-18],
        [m_StatusRight.centerYAnchor constraintEqualToAnchor:m_StatusLeft.centerYAnchor],
    ]];
}

- (void)updateFilterIconsForMode
{
    const bool asymmetric = m_AsymmetricCheck.state == NSControlStateValueOn;
    m_FilterToRightBtn.image = TintedSymbolImage(@"arrow.right", 12, NSFontWeightBold, GreenActionColor());
    m_FilterEqualBtn.image = TintedSymbolImage(@"equal", 12, NSFontWeightBold, SecondaryTextColor());
    m_FilterUnequalBtn.image =
        TintedSymbolImage(@"exclamationmark.triangle.fill", 11.5, NSFontWeightRegular, AmberConflictColor());
    if( asymmetric ) {
        m_FilterToLeftBtn.image = TintedSymbolImage(@"xmark", 12, NSFontWeightBold, RedActionColor());
        m_FilterToLeftBtn.toolTip =
            NSLocalizedString(@"Show right-side items marked for deletion (×)", "Synchronize Folders: filter tooltip");
    }
    else {
        m_FilterToLeftBtn.image = TintedSymbolImage(@"arrow.left", 12, NSFontWeightBold, BlueActionColor());
        m_FilterToLeftBtn.toolTip =
            NSLocalizedString(@"Show files to copy from right to left (←)", "Synchronize Folders: filter tooltip");
    }
    for( NCFolderSyncFilterPillButton *btn in @[
             m_FilterToRightBtn,
             m_FilterEqualBtn,
             m_FilterUnequalBtn,
             m_FilterToLeftBtn,
             m_FilterDuplicatesBtn,
             m_FilterSinglesBtn,
         ] ) {
        [btn syncContentAppearance];
        btn.needsDisplay = true;
    }
}

- (void)showOverWindow:(NSWindow *)_parent
{
    m_KeepAlive = self;
    if( _parent ) {
        const NSRect parent = _parent.frame;
        const NSSize size = self.window.frame.size;
        [self.window setFrameOrigin:NSMakePoint(NSMidX(parent) - (size.width / 2), NSMidY(parent) - (size.height / 2))];
    }
    else
        [self.window center];
    [self showWindow:self];
    // Focus the table rather than the Compare button to avoid a distracting focus ring on open.
    [self.window makeFirstResponder:m_Table];
}

- (void)windowWillClose:(NSNotification *) [[maybe_unused]] _notification
{
    m_Closed = true;
    [self savePersistedOptions];
    if( m_Scan )
        m_Scan->cancelled = true;
    m_Table.dataSource = nil;
    m_Table.delegate = nil;
    m_Table.syncDelegate = nil;
    if( !m_Preparing && !m_SyncRunning && m_PendingOperations == 0 && m_QueuedJobs.empty() )
        dispatch_to_main_queue([self] { m_KeepAlive = nil; });
}

#pragma mark - Path Editing & Browsing

- (bool)commitEditedPathsCheckingNested:(bool)_check_nested
{
    std::string new_left = m_LeftPath;
    std::string new_right = m_RightPath;
    if( m_LeftHost->IsNativeFS() ) {
        NSString *const s = [m_LeftPathCombo.stringValue
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if( s.length > 0 )
            new_left = NormalizeNativeDirPath(s.UTF8String);
    }
    if( m_RightHost->IsNativeFS() ) {
        NSString *const s = [m_RightPathCombo.stringValue
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if( s.length > 0 )
            new_right = NormalizeNativeDirPath(s.UTF8String);
    }

    if( _check_nested && AreHostsNested(m_LeftHost, new_left, m_RightHost, new_right) ) {
        [self showMessage:NSLocalizedString(@"These folders can't be synchronized",
                                            "Synchronize Folders: refusing to synchronize nested folders")
                  details:NSLocalizedString(@"One path points to the same folder as the other, or a folder inside it.",
                                            "Synchronize Folders: refusing to synchronize nested folders")];
        return false;
    }

    const bool changed = (new_left != m_LeftPath) || (new_right != m_RightPath);
    m_LeftPath = std::move(new_left);
    m_RightPath = std::move(new_right);
    if( m_LeftHost->IsNativeFS() ) {
        m_LeftPathCombo.stringValue = ToNS(m_LeftPath);
        m_LeftPathCombo.toolTip = m_LeftPathCombo.stringValue;
    }
    if( m_RightHost->IsNativeFS() ) {
        m_RightPathCombo.stringValue = ToNS(m_RightPath);
        m_RightPathCombo.toolTip = m_RightPathCombo.stringValue;
    }
    if( changed ) {
        [self refreshHostCapabilities];
        if( !m_RightWritable )
            m_AsymmetricCheck.state = NSControlStateValueOff;
        [self updateFilterIconsForMode];
        if( m_HasScanned )
            m_OptionsDirty = true;
    }
    return true;
}

- (void)browseForSide:(bool)_left
{
    if( self.busy )
        return;
    VFSHostPtr host = _left ? m_LeftHost : m_RightHost;
    if( !host->IsNativeFS() )
        return;
    [self commitEditedPathsCheckingNested:false];
    NSOpenPanel *const panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = false;
    panel.canChooseDirectories = true;
    panel.allowsMultipleSelection = false;
    const std::string &current = _left ? m_LeftPath : m_RightPath;
    if( !current.empty() )
        panel.directoryURL = [NSURL fileURLWithPath:ToNS(current) isDirectory:true];

    // Keep the standalone modal panel centered over the Synchronize Folders window
    // (on whichever display it occupies) instead of macOS's default upper-screen center.
    NSWindow *const parent = self.window;
    __block bool adjusting = false;
    const auto center_over_parent = ^(NSWindow *_panel) {
      if( adjusting || !parent || !_panel )
          return;
      const NSSize panel_size = _panel.frame.size;
      if( panel_size.width < 100.0 || panel_size.height < 100.0 )
          return;
      const NSRect parent_frame = parent.frame;
      NSPoint origin = NSMakePoint(std::round(NSMidX(parent_frame) - (panel_size.width * 0.5)),
                                   std::round(NSMidY(parent_frame) - (panel_size.height * 0.5)));
      if( NSScreen *const screen = parent.screen ?: NSScreen.mainScreen ) {
          const NSRect vis = screen.visibleFrame;
          const CGFloat max_x = std::max(NSMinX(vis), NSMaxX(vis) - panel_size.width);
          const CGFloat max_y = std::max(NSMinY(vis), NSMaxY(vis) - panel_size.height);
          origin.x = std::clamp(origin.x, NSMinX(vis), max_x);
          origin.y = std::clamp(origin.y, NSMinY(vis), max_y);
      }
      if( NSEqualPoints(_panel.frame.origin, origin) )
          return;
      adjusting = true;
      [_panel setFrameOrigin:origin];
      adjusting = false;
    };

    NSNotificationCenter *const nc = NSNotificationCenter.defaultCenter;
    NSMutableArray<id<NSObject>> *const observers = [NSMutableArray arrayWithCapacity:3];
    const auto detach_observers = ^{
      for( id<NSObject> obs in observers )
          [nc removeObserver:obs];
      [observers removeAllObjects];
    };

    __weak NSOpenPanel *const weak_panel = panel;
    const auto recenter_while_hidden = ^(NSNotification *) {
      NSOpenPanel *const p = weak_panel;
      if( p && !p.visible )
          center_over_parent(p);
    };
    [observers addObject:[nc addObserverForName:NSWindowDidResizeNotification
                                         object:panel
                                          queue:nil
                                     usingBlock:recenter_while_hidden]];
    [observers addObject:[nc addObserverForName:NSWindowDidMoveNotification
                                         object:panel
                                          queue:nil
                                     usingBlock:recenter_while_hidden]];
    [observers addObject:[nc addObserverForName:NSWindowDidBecomeKeyNotification
                                         object:panel
                                          queue:nil
                                     usingBlock:^(NSNotification *) {
                                       center_over_parent(weak_panel);
                                       detach_observers();
                                     }]];

    center_over_parent(panel);
    const NSModalResponse response = [panel runModal];
    detach_observers();

    if( response != NSModalResponseOK || !panel.URL || m_Closed )
        return;
    NSString *const picked = ToNS(NormalizeNativeDirPath(panel.URL.path.UTF8String));
    if( _left )
        m_LeftPathCombo.stringValue = picked;
    else
        m_RightPathCombo.stringValue = picked;
    [self commitEditedPathsCheckingNested:false];
    [self updateStatusAndControls];
}

- (void)onBrowseLeft:(id) [[maybe_unused]] _sender
{
    [self browseForSide:true];
}

- (void)onBrowseRight:(id) [[maybe_unused]] _sender
{
    [self browseForSide:false];
}

- (void)controlTextDidEndEditing:(NSNotification *)_notification
{
    if( _notification.object == m_LeftPathCombo || _notification.object == m_RightPathCombo )
        [self commitEditedPathsCheckingNested:false];
    if( m_HasScanned ) {
        m_OptionsDirty = true;
        [self updateStatusAndControls];
    }
}

- (void)comboBoxSelectionDidChange:(NSNotification *)_notification
{
    NSComboBox *const cb = nc::objc_cast<NSComboBox>(_notification.object);
    if( cb && cb.indexOfSelectedItem >= 0 ) {
        if( NSString *const picked = nc::objc_cast<NSString>([cb itemObjectValueAtIndex:cb.indexOfSelectedItem]) )
            cb.stringValue = picked;
    }
    if( cb == m_LeftPathCombo || cb == m_RightPathCombo )
        [self commitEditedPathsCheckingNested:false];
    if( m_HasScanned ) {
        m_OptionsDirty = true;
        [self updateStatusAndControls];
    }
}

#pragma mark - Scanning & Filtering

- (bool)busy
{
    return m_Scanning || m_Preparing || m_SyncRunning || m_PendingOperations != 0 || !m_QueuedJobs.empty();
}

- (dc::DisplayFilter)currentDisplayFilter
{
    return dc::DisplayFilter{
        .show_to_right = m_FilterToRightBtn.state == NSControlStateValueOn,
        .show_equal = m_FilterEqualBtn.state == NSControlStateValueOn,
        .show_unequal = m_FilterUnequalBtn.state == NSControlStateValueOn,
        .show_to_left = m_FilterToLeftBtn.state == NSControlStateValueOn,
        .show_duplicates = m_FilterDuplicatesBtn.state == NSControlStateValueOn,
        .show_singles = m_FilterSinglesBtn.state == NSControlStateValueOn,
    };
}

- (void)onCompareOrStop:(id) [[maybe_unused]] _sender
{
    if( m_Scanning ) {
        if( m_Scan )
            m_Scan->cancelled = true;
        m_Scanning = false;
        [m_Spinner stopAnimation:self];
        m_StatusLeft.stringValue = NSLocalizedString(@"Comparison stopped", "Synchronize Folders: status");
        [self updateStatusAndControls];
        return;
    }
    [self startCompare];
}

- (void)startCompare
{
    if( m_Closed || m_Preparing || m_SyncRunning || m_PendingOperations != 0 || !m_QueuedJobs.empty() )
        return;
    if( ![self commitEditedPathsCheckingNested:true] )
        return;
    [self savePersistedOptions];
    [self recordCurrentDirectoriesInHistory];

    m_OptionsDirty = false;
    m_ShowScanSummary = false;
    if( m_Scan )
        m_Scan->cancelled = true;
    m_Scan = std::make_shared<ScanState>();
    const auto scan = m_Scan;

    m_Entries.clear();
    m_Actions.clear();
    m_DisplayRows.clear();
    [m_Table reloadData];
    [m_Spinner startAnimation:self];
    m_StatusLeft.stringValue = NSLocalizedString(@"Comparing…", "Synchronize Folders: status");
    m_StatusRight.stringValue = @"";
    m_Scanning = true;
    [self updateStatusAndControls];

    dc::Options options;
    options.compare_contents = m_CompareContentsCheck.state == NSControlStateValueOn;
    options.ignore_date = m_IgnoreDateCheck.state == NSControlStateValueOn;
    options.include_subfolders = m_SubdirsCheck.state == NSControlStateValueOn;
    options.expand_single_side_folders = true;
    options.include_empty_dirs = m_EmptyDirsCheck.state == NSControlStateValueOn;
    options.case_insensitive = m_CaseInsensitive;
    options.filter_mask = m_FilterCombo.stringValue.UTF8String ?: "";
    if( m_OnlySelectedCheck.enabled && m_OnlySelectedCheck.state == NSControlStateValueOn )
        options.only_selected_names = m_SelectedNames;
    options.cancel = [scan] { return scan->cancelled.load(); };

    __weak NCDeepCompareWindowController *weak_self = self;
    options.progress = [weak_self, scan](const std::string &_relative_dir) {
        using namespace std::chrono;
        const int64_t now = duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
        if( now - scan->last_progress_ms.load() < 150 )
            return;
        scan->last_progress_ms = now;
        dispatch_to_main_queue([weak_self, scan, dir = _relative_dir] {
            NCDeepCompareWindowController *const me = weak_self;
            if( me && !me->m_Closed && scan == me->m_Scan && me->m_Scanning ) {
                me->m_StatusLeft.stringValue =
                    [NSString stringWithFormat:NSLocalizedString(@"Comparing %@…", "Synchronize Folders: status"),
                                               ToNS(dir.empty() ? std::string("/") : dir)];
            }
        });
    };

    dispatch_to_background([weak_self,
                            scan,
                            options,
                            left_host = m_LeftHost,
                            left_path = m_LeftPath,
                            right_host = m_RightHost,
                            right_path = m_RightPath] {
        scan->left_root = dc::IdentifyCopyRoot(*left_host, left_path, options.cancel);
        scan->right_root = dc::IdentifyCopyRoot(*right_host, right_path, options.cancel);
        auto result = dc::Compare(*left_host, left_path, *right_host, right_path, options);
        dispatch_to_main_queue([weak_self, scan, result = std::move(result)]() mutable {
            NCDeepCompareWindowController *const me = weak_self;
            if( !me || scan != me->m_Scan || scan->cancelled )
                return;
            [me scanFinished:std::move(result)];
        });
    });
}

- (void)scanFinished:(std::expected<std::vector<dc::Entry>, Error>)_result
{
    m_Scanning = false;
    [m_Spinner stopAnimation:self];
    if( !_result ) {
        m_StatusLeft.stringValue =
            [NSString stringWithFormat:NSLocalizedString(@"Comparison failed: %@", "Synchronize Folders: status"),
                                       ToNS(_result.error().LocalizedFailureReason())];
        [self updateStatusAndControls];
        return;
    }
    m_Entries = std::move(*_result);
    m_HasScanned = true;
    m_ShowScanSummary = true;
    [self recomputeDefaultActions];
    [self rebuildDisplayRows];
    [self updateStatusAndControls];
}

- (void)recomputeDefaultActions
{
    const bool asymmetric = m_AsymmetricCheck.state == NSControlStateValueOn;
    m_Actions.resize(m_Entries.size());
    for( size_t i = 0; i < m_Entries.size(); ++i )
        m_Actions[i] = dc::DefaultSyncAction(m_Entries[i], asymmetric, m_LeftWritable, m_RightWritable);
}

- (void)rebuildDisplayRows
{
    m_DisplayRows =
        dc::BuildDisplayRows(m_Entries, m_Actions, [self currentDisplayFilter], m_SortColumn, m_SortAscending);
    [m_Table reloadData];
}

- (std::vector<size_t>)visibleEntryIndices
{
    std::vector<size_t> indices;
    indices.reserve(m_DisplayRows.size());
    for( const auto &row : m_DisplayRows )
        if( !row.is_group_header )
            indices.push_back(row.entry_index);
    return indices;
}

- (std::vector<size_t>)selectedEntryIndices
{
    std::vector<size_t> indices;
    NSIndexSet *const sel = m_Table.selectedRowIndexes;
    for( NSUInteger r = sel.firstIndex; r != NSNotFound; r = [sel indexGreaterThanIndex:r] ) {
        if( r < m_DisplayRows.size() && !m_DisplayRows[r].is_group_header )
            indices.push_back(m_DisplayRows[r].entry_index);
    }
    return indices;
}

- (void)updateStatusAndControls
{
    const bool working_ops = m_Preparing || m_SyncRunning || m_PendingOperations != 0 || !m_QueuedJobs.empty();
    const bool busy = m_Scanning || working_ops;

    m_CompareBtn.title = m_Scanning ? NSLocalizedString(@"Stop", "Synchronize Folders: button")
                                    : NSLocalizedString(@"Compare", "Synchronize Folders: button");
    m_CompareBtn.enabled = !working_ops;

    m_LeftPathCombo.enabled = !busy && m_LeftHost->IsNativeFS();
    m_LeftBrowseBtn.enabled = !busy && m_LeftHost->IsNativeFS();
    m_RightPathCombo.enabled = !busy && m_RightHost->IsNativeFS();
    m_RightBrowseBtn.enabled = !busy && m_RightHost->IsNativeFS();
    m_FilterCombo.enabled = !busy;

    m_AsymmetricCheck.enabled = !busy && m_RightWritable;
    m_SubdirsCheck.enabled = !busy;
    m_EmptyDirsCheck.enabled = !busy;
    m_CompareContentsCheck.enabled = !busy;
    m_IgnoreDateCheck.enabled = !busy;
    m_OnlySelectedCheck.enabled = !busy && !m_SelectedNames.empty();

    const std::vector<size_t> visible = [self visibleEntryIndices];
    const dc::SyncStats stats = dc::ComputeSyncStats(m_Entries, m_Actions, visible);

    m_SyncBtn.enabled = !busy && m_HasScanned && stats.TotalPendingActions() > 0;
    m_SyncBtn.bezelColor = m_SyncBtn.enabled ? NSColor.controlAccentColor : nil;

    if( !busy ) {
        if( !m_HasScanned ) {
            m_StatusLeft.stringValue =
                NSLocalizedString(@"Click Compare to analyze differences between the left and right folders.",
                                  "Synchronize Folders: initial status");
            m_StatusRight.stringValue = @"";
        }
        else {
            if( m_ShowScanSummary ) {
                NSString *summary =
                    [NSString stringWithFormat:
                                  NSLocalizedString(
                                      @"Items found: %zu (Same: %zu, Different: %zu, Left only: %zu, Right only: %zu)",
                                      "Synchronize Folders: summary status"),
                                  stats.total_items,
                                  stats.same_count,
                                  stats.different_count,
                                  stats.left_only_count,
                                  stats.right_only_count];
                if( m_OptionsDirty ) {
                    summary = [summary
                        stringByAppendingFormat:@"  ·  %@",
                                                NSLocalizedString(@"Options changed — click Compare to refresh",
                                                                  "Synchronize Folders: dirty hint")];
                }
                m_StatusLeft.stringValue = summary;
            }

            NSMutableAttributedString *right_summary = [[NSMutableAttributedString alloc] init];
            NSFont *const font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
            const auto append_seg = [&](NSString *_text, NSColor *_color) {
                if( right_summary.length > 0 ) {
                    [right_summary appendAttributedString:[[NSAttributedString alloc]
                                                              initWithString:@"   ·   "
                                                                  attributes:@{
                                                                      NSFontAttributeName: font,
                                                                      NSForegroundColorAttributeName: MutedTextColor(),
                                                                  }]];
                }
                [right_summary
                    appendAttributedString:[[NSAttributedString alloc] initWithString:_text
                                                                           attributes:@{
                                                                               NSFontAttributeName: font,
                                                                               NSForegroundColorAttributeName: _color,
                                                                           }]];
            };

            const size_t r_cnt = stats.copy_to_right_files + stats.copy_to_right_dirs;
            const size_t l_cnt = stats.copy_to_left_files + stats.copy_to_left_dirs;
            const size_t d_cnt =
                stats.delete_right_files + stats.delete_right_dirs + stats.delete_left_files + stats.delete_left_dirs;
            if( r_cnt > 0 ) {
                NSString *const s = [NSString
                    stringWithFormat:@"→ %zu (%@)",
                                     r_cnt,
                                     [m_SizeFormatter
                                         stringFromByteCount:static_cast<long long>(stats.copy_to_right_bytes)]];
                append_seg(s, GreenActionColor());
            }
            if( l_cnt > 0 ) {
                NSString *const s = [NSString
                    stringWithFormat:@"← %zu (%@)",
                                     l_cnt,
                                     [m_SizeFormatter
                                         stringFromByteCount:static_cast<long long>(stats.copy_to_left_bytes)]];
                append_seg(s, BlueActionColor());
            }
            if( d_cnt > 0 ) {
                append_seg([NSString stringWithFormat:@"× %zu", d_cnt], RedActionColor());
            }
            m_StatusRight.attributedStringValue = right_summary;
        }
    }
}

#pragma mark - Option & Filter Handlers

- (void)onAsymmetricChanged:(id) [[maybe_unused]] _sender
{
    [self updateFilterIconsForMode];
    [self savePersistedOptions];
    if( m_HasScanned && !self.busy ) {
        [self recomputeDefaultActions];
        [self rebuildDisplayRows];
    }
    [self updateStatusAndControls];
}

- (void)onScanOptionChanged:(id) [[maybe_unused]] _sender
{
    [self savePersistedOptions];
    if( m_HasScanned )
        m_OptionsDirty = true;
    [self updateStatusAndControls];
}

- (void)onDisplayFilterChanged:(id)_sender
{
    if( auto btn = nc::objc_cast<NCFolderSyncFilterPillButton>(_sender) ) {
        [btn syncContentAppearance];
        btn.needsDisplay = true;
    }
    [self savePersistedOptions];
    if( m_HasScanned && !self.busy )
        [self rebuildDisplayRows];
    [self updateStatusAndControls];
}

- (void)onClose:(id) [[maybe_unused]] _sender
{
    [self.window performClose:self];
}

#pragma mark - Table DataSource & Delegate

- (NSInteger)numberOfRowsInTableView:(NSTableView *) [[maybe_unused]] _table_view
{
    return static_cast<NSInteger>(m_DisplayRows.size());
}

- (BOOL)tableView:(NSTableView *) [[maybe_unused]] _table_view isGroupRow:(NSInteger)_row
{
    return _row >= 0 && static_cast<size_t>(_row) < m_DisplayRows.size() &&
           m_DisplayRows[static_cast<size_t>(_row)].is_group_header;
}

- (BOOL)tableView:(NSTableView *) [[maybe_unused]] _table_view shouldSelectRow:(NSInteger)_row
{
    return _row >= 0 && static_cast<size_t>(_row) < m_DisplayRows.size() &&
           !m_DisplayRows[static_cast<size_t>(_row)].is_group_header;
}

- (NSTableRowView *)tableView:(NSTableView *) [[maybe_unused]] _table_view rowViewForRow:(NSInteger)_row
{
    if( _row >= 0 && static_cast<size_t>(_row) < m_DisplayRows.size() &&
        m_DisplayRows[static_cast<size_t>(_row)].is_group_header ) {
        return [[NCFolderSyncGroupRowView alloc] init];
    }
    return nil;
}

- (NSString *)formatSizeForSide:(const std::optional<dc::Side> &)_side
{
    if( !_side )
        return @"";
    switch( _side->kind ) {
        case dc::Kind::Folder:
            return NSLocalizedString(@"<DIR>", "Synchronize Folders: folder size marker");
        case dc::Kind::Symlink:
            return NSLocalizedString(@"<LINK>", "Synchronize Folders: symlink marker");
        case dc::Kind::Special:
            return NSLocalizedString(@"<SPEC>", "Synchronize Folders: special file marker");
        case dc::Kind::RegularFile:
            if( _side->size )
                return [m_DecimalNumberFormatter stringFromNumber:@(*_side->size)] ?: @"";
            return @"";
    }
    return @"";
}

- (NSString *)formatDateForSide:(const std::optional<dc::Side> &)_side
{
    if( !_side || !_side->mtime )
        return @"";
    return [m_DateFormatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:static_cast<double>(*_side->mtime)]];
}

- (NSString *)formatNameForSide:(const std::optional<dc::Side> &)_side
{
    if( !_side )
        return @"";
    const auto [dir, leaf] = SplitParent(_side->path);
    (void)dir;
    if( _side->kind == dc::Kind::Folder )
        return [NSString stringWithFormat:@"%@/", ToNS(leaf)];
    if( _side->kind == dc::Kind::Symlink && _side->symlink_target )
        return [NSString stringWithFormat:@"%@ → %@", ToNS(leaf), ToNS(*_side->symlink_target)];
    return ToNS(leaf);
}

- (NSView *)tableView:(NSTableView *)_table_view viewForTableColumn:(NSTableColumn *)_column row:(NSInteger)_row
{
    if( _row < 0 || static_cast<size_t>(_row) >= m_DisplayRows.size() )
        return nil;
    const dc::DisplayRow &drow = m_DisplayRows[static_cast<size_t>(_row)];

    if( drow.is_group_header ) {
        NSTableCellView *cell = [_table_view makeViewWithIdentifier:@"group_header" owner:self];
        if( !cell ) {
            cell = [[NSTableCellView alloc] init];
            cell.identifier = @"group_header";
            NSImageView *const iv = [[NSImageView alloc] init];
            iv.translatesAutoresizingMaskIntoConstraints = false;
            iv.image = TintedSymbolImage(@"folder", 12, NSFontWeightMedium, SecondaryTextColor());
            NSTextField *const tf = [NSTextField labelWithString:@""];
            tf.translatesAutoresizingMaskIntoConstraints = false;
            tf.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
            tf.textColor = SecondaryTextColor();
            tf.lineBreakMode = NSLineBreakByTruncatingMiddle;
            [cell addSubview:iv];
            [cell addSubview:tf];
            cell.imageView = iv;
            cell.textField = tf;
            [NSLayoutConstraint activateConstraints:@[
                [iv.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:8],
                [iv.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
                [iv.widthAnchor constraintEqualToConstant:15],
                [tf.leadingAnchor constraintEqualToAnchor:iv.trailingAnchor constant:6],
                [tf.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-8],
                [tf.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
            ]];
        }
        cell.textField.stringValue = [NSString stringWithFormat:@"%@/", ToNS(drow.group_dir)];
        return cell;
    }

    if( !_column )
        return nil;

    const dc::Entry &entry = m_Entries[drow.entry_index];
    const dc::SyncAction action = m_Actions[drow.entry_index];
    NSString *const col_id = _column.identifier;

    if( [col_id isEqualToString:kColAction] ) {
        NCFolderSyncActionBadgeCellView *cell = [_table_view makeViewWithIdentifier:kColAction owner:self];
        if( !cell ) {
            cell = [[NCFolderSyncActionBadgeCellView alloc] init];
            cell.identifier = kColAction;

            NCFolderSyncSurfaceView *const badge = [[NCFolderSyncSurfaceView alloc] initWithFrame:NSZeroRect];
            badge.translatesAutoresizingMaskIntoConstraints = false;
            badge.cornerRadiusValue = 9.0;

            NSTextField *const text = [NSTextField labelWithString:@""];
            text.translatesAutoresizingMaskIntoConstraints = false;
            text.font = [NSFont systemFontOfSize:13 weight:NSFontWeightBold];
            text.alignment = NSTextAlignmentCenter;

            [badge addSubview:text];
            [cell addSubview:badge];
            cell.badgeView = badge;
            cell.textField = text;

            [NSLayoutConstraint activateConstraints:@[
                [badge.centerXAnchor constraintEqualToAnchor:cell.centerXAnchor],
                [badge.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
                [badge.widthAnchor constraintEqualToConstant:34],
                [badge.heightAnchor constraintEqualToConstant:18],
                [text.centerXAnchor constraintEqualToAnchor:badge.centerXAnchor],
                [text.centerYAnchor constraintEqualToAnchor:badge.centerYAnchor],
            ]];
        }
        const auto [glyph_color, pill_fill] = ActionBadgeColors(entry, action);
        cell.textField.stringValue = ActionSymbolString(entry, action);
        cell.toolTip = ActionTooltip(entry, action);
        cell.normalTextColor = glyph_color;
        cell.normalPillFill = pill_fill;
        [cell applyStyle];
        return cell;
    }

    NCFolderSyncCellView *cell = [_table_view makeViewWithIdentifier:col_id owner:self];
    if( !cell ) {
        cell = [[NCFolderSyncCellView alloc] init];
        cell.identifier = col_id;
        NSTextField *const text = [NSTextField labelWithString:@""];
        text.translatesAutoresizingMaskIntoConstraints = false;
        text.lineBreakMode = NSLineBreakByTruncatingMiddle;
        if( [col_id isEqualToString:kColLeftSize] || [col_id isEqualToString:kColRightSize] ) {
            text.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
            text.alignment = NSTextAlignmentRight;
        }
        else if( [col_id isEqualToString:kColLeftDate] || [col_id isEqualToString:kColRightDate] ) {
            text.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
            text.alignment = NSTextAlignmentLeft;
        }
        else {
            text.font = [NSFont systemFontOfSize:13 weight:NSFontWeightRegular];
            text.alignment = NSTextAlignmentLeft;
        }
        [cell addSubview:text];
        cell.textField = text;
        [NSLayoutConstraint activateConstraints:@[
            [text.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:4],
            [text.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-4],
            [text.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];
    }

    const bool skipped = IsSkippedEntry(entry, action);
    const bool is_equal = (action == dc::SyncAction::None && entry.difference == dc::Difference::Same);
    NSColor *name_color = PrimaryTextColor();
    if( skipped )
        name_color = MutedTextColor();
    else if( is_equal )
        name_color = SecondaryTextColor();
    NSColor *const meta_color = skipped ? MutedTextColor() : SecondaryTextColor();

    NSString *value = @"";
    NSColor *color = name_color;
    NSString *tooltip = nil;

    if( [col_id isEqualToString:kColLeftName] ) {
        value = [self formatNameForSide:entry.left];
        color = (action == dc::SyncAction::DeleteLeft || action == dc::SyncAction::DeleteBoth) ? RedActionColor()
                                                                                               : name_color;
        if( entry.left )
            tooltip = ToNS(entry.left->path);
    }
    else if( [col_id isEqualToString:kColLeftSize] ) {
        value = [self formatSizeForSide:entry.left];
        color = meta_color;
    }
    else if( [col_id isEqualToString:kColLeftDate] ) {
        value = [self formatDateForSide:entry.left];
        color = meta_color;
    }
    else if( [col_id isEqualToString:kColRightDate] ) {
        value = [self formatDateForSide:entry.right];
        color = meta_color;
    }
    else if( [col_id isEqualToString:kColRightSize] ) {
        value = [self formatSizeForSide:entry.right];
        color = meta_color;
    }
    else if( [col_id isEqualToString:kColRightName] ) {
        value = [self formatNameForSide:entry.right];
        color = (action == dc::SyncAction::DeleteRight || action == dc::SyncAction::DeleteBoth) ? RedActionColor()
                                                                                                : name_color;
        if( entry.right )
            tooltip = ToNS(entry.right->path);
    }

    cell.textField.stringValue = value ?: @"";
    cell.textField.toolTip = tooltip;
    cell.normalColor = color;
    cell.textField.textColor =
        cell.backgroundStyle == NSBackgroundStyleEmphasized ? NSColor.alternateSelectedControlTextColor : color;
    return cell;
}

- (void)tableView:(NSTableView *)_table_view
    sortDescriptorsDidChange:(NSArray<NSSortDescriptor *> *) [[maybe_unused]] _old
{
    NSSortDescriptor *const sd = _table_view.sortDescriptors.firstObject;
    if( !sd )
        return;
    NSString *const key = sd.key;
    if( [key isEqualToString:kColLeftName] )
        m_SortColumn = dc::DisplaySortColumn::LeftName;
    else if( [key isEqualToString:kColLeftSize] )
        m_SortColumn = dc::DisplaySortColumn::LeftSize;
    else if( [key isEqualToString:kColLeftDate] )
        m_SortColumn = dc::DisplaySortColumn::LeftDate;
    else if( [key isEqualToString:kColAction] )
        m_SortColumn = dc::DisplaySortColumn::Action;
    else if( [key isEqualToString:kColRightDate] )
        m_SortColumn = dc::DisplaySortColumn::RightDate;
    else if( [key isEqualToString:kColRightSize] )
        m_SortColumn = dc::DisplaySortColumn::RightSize;
    else if( [key isEqualToString:kColRightName] )
        m_SortColumn = dc::DisplaySortColumn::RightName;
    m_SortAscending = sd.ascending;
    [self rebuildDisplayRows];
}

#pragma mark - Table Interaction & Context Menu

- (void)reloadModifiedEntriesInPlace:(const std::vector<size_t> &)_indices
{
    const dc::DisplayFilter filter = [self currentDisplayFilter];
    const bool needs_full_rebuild =
        (m_SortColumn == dc::DisplaySortColumn::Action) || std::ranges::any_of(_indices, [&](const size_t _idx) {
            return _idx < m_Entries.size() && !dc::MatchesDisplayFilter(m_Entries[_idx], m_Actions[_idx], filter);
        });
    if( needs_full_rebuild ) {
        NSIndexSet *const prev_sel = m_Table.selectedRowIndexes;
        [self rebuildDisplayRows];
        if( prev_sel.count > 0 )
            [m_Table selectRowIndexes:prev_sel byExtendingSelection:false];
        return;
    }

    NSMutableIndexSet *const rows = [NSMutableIndexSet indexSet];
    std::unordered_set<size_t> wanted(_indices.begin(), _indices.end());
    for( size_t r = 0; r < m_DisplayRows.size(); ++r ) {
        if( !m_DisplayRows[r].is_group_header && wanted.contains(m_DisplayRows[r].entry_index) )
            [rows addIndex:r];
    }
    if( rows.count > 0 ) {
        [m_Table
            reloadDataForRowIndexes:rows
                      columnIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, m_Table.numberOfColumns)]];
    }
}

- (void)applyAction:(dc::SyncAction)_action toEntryIndices:(const std::vector<size_t> &)_indices
{
    if( self.busy || _indices.empty() )
        return;
    std::vector<size_t> modified;
    modified.reserve(_indices.size());
    for( const size_t idx : _indices ) {
        if( idx >= m_Entries.size() )
            continue;
        if( dc::IsActionAllowed(m_Entries[idx], _action, m_LeftWritable, m_RightWritable) &&
            m_Actions[idx] != _action ) {
            m_Actions[idx] = _action;
            modified.push_back(idx);
        }
    }
    if( !modified.empty() ) {
        [self reloadModifiedEntriesInPlace:modified];
        [self updateStatusAndControls];
    }
}

- (void)cycleActionsForRows:(NSIndexSet *)_rows
{
    if( self.busy || _rows.count == 0 )
        return;
    const bool asymmetric = m_AsymmetricCheck.state == NSControlStateValueOn;
    std::vector<size_t> modified;
    for( NSUInteger r = _rows.firstIndex; r != NSNotFound; r = [_rows indexGreaterThanIndex:r] ) {
        if( r >= m_DisplayRows.size() || m_DisplayRows[r].is_group_header )
            continue;
        const size_t idx = m_DisplayRows[r].entry_index;
        const dc::SyncAction next =
            dc::NextSyncAction(m_Entries[idx], m_Actions[idx], asymmetric, m_LeftWritable, m_RightWritable);
        if( next != m_Actions[idx] ) {
            m_Actions[idx] = next;
            modified.push_back(idx);
        }
    }
    if( !modified.empty() ) {
        [self reloadModifiedEntriesInPlace:modified];
        [self updateStatusAndControls];
    }
}

- (void)onTableSingleClick:(id) [[maybe_unused]] _sender
{
    if( self.busy )
        return;
    const NSInteger row = m_Table.clickedRow;
    const NSInteger col = m_Table.clickedColumn;
    if( row < 0 || col < 0 || static_cast<size_t>(row) >= m_DisplayRows.size() )
        return;
    if( m_DisplayRows[static_cast<size_t>(row)].is_group_header )
        return;
    if( ![m_Table.tableColumns[static_cast<NSUInteger>(col)].identifier isEqualToString:kColAction] )
        return;

    NSIndexSet *rows = [m_Table isRowSelected:row] ? m_Table.selectedRowIndexes : [NSIndexSet indexSetWithIndex:row];
    [self cycleActionsForRows:rows];
}

- (void)viewEntry:(const dc::Entry &)_entry preferLeft:(bool)_prefer_left
{
    if( !self.viewFile )
        return;
    const bool left_file = _entry.left && _entry.left->kind == dc::Kind::RegularFile;
    const bool right_file = _entry.right && _entry.right->kind == dc::Kind::RegularFile;
    const bool use_left = (_prefer_left && left_file) || (!right_file && left_file);
    if( use_left )
        self.viewFile(m_LeftHost, AbsoluteItemPath(m_LeftPath, _entry.left->path));
    else if( right_file )
        self.viewFile(m_RightHost, AbsoluteItemPath(m_RightPath, _entry.right->path));
}

- (void)onTableDoubleClick:(id) [[maybe_unused]] _sender
{
    const NSInteger row = m_Table.clickedRow;
    const NSInteger col = m_Table.clickedColumn;
    if( row < 0 || static_cast<size_t>(row) >= m_DisplayRows.size() )
        return;
    const dc::DisplayRow &drow = m_DisplayRows[static_cast<size_t>(row)];
    if( drow.is_group_header )
        return;
    if( col >= 0 && [m_Table.tableColumns[static_cast<NSUInteger>(col)].identifier isEqualToString:kColAction] )
        return;
    const bool prefer_left =
        col < 0 || [m_Table.tableColumns[static_cast<NSUInteger>(col)].identifier isEqualToString:kColLeftName] ||
        [m_Table.tableColumns[static_cast<NSUInteger>(col)].identifier isEqualToString:kColLeftSize] ||
        [m_Table.tableColumns[static_cast<NSUInteger>(col)].identifier isEqualToString:kColLeftDate];
    [self viewEntry:m_Entries[drow.entry_index] preferLeft:prefer_left];
}

- (void)syncTableToggleSpace:(NSTableView *) [[maybe_unused]] _table
{
    [self cycleActionsForRows:m_Table.selectedRowIndexes];
}

- (void)syncTableViewFocused:(NSTableView *) [[maybe_unused]] _table
{
    const NSInteger row = m_Table.selectedRow;
    if( row < 0 || static_cast<size_t>(row) >= m_DisplayRows.size() )
        return;
    const dc::DisplayRow &drow = m_DisplayRows[static_cast<size_t>(row)];
    if( !drow.is_group_header )
        [self viewEntry:m_Entries[drow.entry_index] preferLeft:true];
}

- (std::vector<size_t>)contextTargetEntryIndicesForClickedRow:(NSInteger)_row
{
    if( _row >= 0 && static_cast<size_t>(_row) < m_DisplayRows.size() ) {
        if( m_DisplayRows[static_cast<size_t>(_row)].is_group_header ) {
            std::vector<size_t> group_entries;
            for( size_t i = static_cast<size_t>(_row) + 1; i < m_DisplayRows.size(); ++i ) {
                if( m_DisplayRows[i].is_group_header )
                    break;
                group_entries.push_back(m_DisplayRows[i].entry_index);
            }
            return group_entries;
        }
        if( ![m_Table isRowSelected:_row] )
            [m_Table selectRowIndexes:[NSIndexSet indexSetWithIndex:_row] byExtendingSelection:false];
    }
    return [self selectedEntryIndices];
}

- (NSMenu *)syncTableContextMenuForRow:(NSInteger)_row
{
    if( self.busy )
        return nil;
    const std::vector<size_t> targets = [self contextTargetEntryIndicesForClickedRow:_row];
    if( targets.empty() )
        return nil;

    NSMenu *const menu = [[NSMenu alloc] init];
    menu.autoenablesItems = false;

    const auto any_allowed = [&](dc::SyncAction _act) {
        return std::ranges::any_of(targets, [&](size_t _idx) {
            return dc::IsActionAllowed(m_Entries[_idx], _act, m_LeftWritable, m_RightWritable);
        });
    };

    const auto add_item = [&](NSString *_title, SEL _sel, bool _enabled, NSInteger _tag = 0) {
        NSMenuItem *const item = [[NSMenuItem alloc] initWithTitle:_title action:_sel keyEquivalent:@""];
        item.target = self;
        item.enabled = _enabled;
        item.tag = _tag;
        [menu addItem:item];
    };

    add_item(NSLocalizedString(@"Copy to Right (→)", "Synchronize Folders: context menu"),
             @selector(onCtxSetAction:),
             any_allowed(dc::SyncAction::CopyToRight),
             static_cast<NSInteger>(dc::SyncAction::CopyToRight));
    add_item(NSLocalizedString(@"Copy to Left (←)", "Synchronize Folders: context menu"),
             @selector(onCtxSetAction:),
             any_allowed(dc::SyncAction::CopyToLeft),
             static_cast<NSInteger>(dc::SyncAction::CopyToLeft));
    add_item(NSLocalizedString(@"Restore Default Action", "Synchronize Folders: context menu"),
             @selector(onCtxRestoreDefault:),
             true);
    add_item(NSLocalizedString(@"Do Not Synchronize", "Synchronize Folders: context menu"),
             @selector(onCtxSetAction:),
             true,
             static_cast<NSInteger>(dc::SyncAction::None));

    [menu addItem:[NSMenuItem separatorItem]];

    add_item(NSLocalizedString(@"Mark to Delete Left (×)", "Synchronize Folders: context menu"),
             @selector(onCtxSetAction:),
             any_allowed(dc::SyncAction::DeleteLeft),
             static_cast<NSInteger>(dc::SyncAction::DeleteLeft));
    add_item(NSLocalizedString(@"Mark to Delete Right (×)", "Synchronize Folders: context menu"),
             @selector(onCtxSetAction:),
             any_allowed(dc::SyncAction::DeleteRight),
             static_cast<NSInteger>(dc::SyncAction::DeleteRight));
    add_item(NSLocalizedString(@"Mark to Delete Both (×)", "Synchronize Folders: context menu"),
             @selector(onCtxSetAction:),
             any_allowed(dc::SyncAction::DeleteBoth),
             static_cast<NSInteger>(dc::SyncAction::DeleteBoth));

    if( targets.size() == 1 ) {
        const dc::Entry &e = m_Entries[targets.front()];
        [menu addItem:[NSMenuItem separatorItem]];
        const bool left_file = e.left && e.left->kind == dc::Kind::RegularFile;
        const bool right_file = e.right && e.right->kind == dc::Kind::RegularFile;
        add_item(NSLocalizedString(@"View Left", "Synchronize Folders: context menu"),
                 @selector(onCtxViewLeft:),
                 left_file && self.viewFile != nullptr);
        add_item(NSLocalizedString(@"View Right", "Synchronize Folders: context menu"),
                 @selector(onCtxViewRight:),
                 right_file && self.viewFile != nullptr);

        const bool can_opendiff = left_file && right_file && m_LeftHost->IsNativeFS() && m_RightHost->IsNativeFS() &&
                                  access("/usr/bin/opendiff", X_OK) == 0;
        if( can_opendiff ) {
            add_item(NSLocalizedString(@"Compare Left & Right (FileMerge)", "Synchronize Folders: context menu"),
                     @selector(onCtxCompareExternalDiff:),
                     true);
        }

        [menu addItem:[NSMenuItem separatorItem]];
        add_item(NSLocalizedString(@"Reveal in Left Panel", "Synchronize Folders: context menu"),
                 @selector(onCtxRevealLeft:),
                 e.left.has_value() && self.revealInPanel != nullptr);
        add_item(NSLocalizedString(@"Reveal in Right Panel", "Synchronize Folders: context menu"),
                 @selector(onCtxRevealRight:),
                 e.right.has_value() && self.revealInPanel != nullptr);
        add_item(NSLocalizedString(@"Copy Left Path", "Synchronize Folders: context menu"),
                 @selector(onCtxCopyLeftPath:),
                 e.left.has_value());
        add_item(NSLocalizedString(@"Copy Right Path", "Synchronize Folders: context menu"),
                 @selector(onCtxCopyRightPath:),
                 e.right.has_value());
    }

    return menu;
}

- (std::vector<size_t>)activeContextIndices
{
    const NSInteger clicked = m_Table.clickedRow;
    if( clicked >= 0 && static_cast<size_t>(clicked) < m_DisplayRows.size() &&
        m_DisplayRows[static_cast<size_t>(clicked)].is_group_header ) {
        return [self contextTargetEntryIndicesForClickedRow:clicked];
    }
    return [self selectedEntryIndices];
}

- (void)onCtxSetAction:(NSMenuItem *)_sender
{
    const auto action = static_cast<dc::SyncAction>(_sender.tag);
    [self applyAction:action toEntryIndices:[self activeContextIndices]];
}

- (void)onCtxRestoreDefault:(id) [[maybe_unused]] _sender
{
    if( self.busy )
        return;
    const bool asymmetric = m_AsymmetricCheck.state == NSControlStateValueOn;
    std::vector<size_t> modified;
    for( const size_t idx : [self activeContextIndices] ) {
        if( idx < m_Entries.size() ) {
            const auto def = dc::DefaultSyncAction(m_Entries[idx], asymmetric, m_LeftWritable, m_RightWritable);
            if( m_Actions[idx] != def ) {
                m_Actions[idx] = def;
                modified.push_back(idx);
            }
        }
    }
    if( !modified.empty() ) {
        [self reloadModifiedEntriesInPlace:modified];
        [self updateStatusAndControls];
    }
}

- (void)onCtxViewLeft:(id) [[maybe_unused]] _sender
{
    const auto indices = [self selectedEntryIndices];
    if( indices.size() == 1 )
        [self viewEntry:m_Entries[indices.front()] preferLeft:true];
}

- (void)onCtxViewRight:(id) [[maybe_unused]] _sender
{
    const auto indices = [self selectedEntryIndices];
    if( indices.size() == 1 )
        [self viewEntry:m_Entries[indices.front()] preferLeft:false];
}

- (void)onCtxCompareExternalDiff:(id) [[maybe_unused]] _sender
{
    const auto indices = [self selectedEntryIndices];
    if( indices.size() != 1 )
        return;
    const dc::Entry &e = m_Entries[indices.front()];
    if( !e.left || !e.right || !m_LeftHost->IsNativeFS() || !m_RightHost->IsNativeFS() )
        return;
    NSTask *const task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/opendiff"];
    task.arguments = @[
        ToNS(AbsoluteItemPath(m_LeftPath, e.left->path)),
        ToNS(AbsoluteItemPath(m_RightPath, e.right->path)),
    ];
    NSError *err = nil;
    if( ![task launchAndReturnError:&err] && err ) {
        [self showMessage:NSLocalizedString(@"Could not launch FileMerge", "Synchronize Folders: alert")
                  details:err.localizedDescription];
    }
}

- (void)onCtxRevealLeft:(id) [[maybe_unused]] _sender
{
    const auto indices = [self selectedEntryIndices];
    if( indices.size() != 1 || !self.revealInPanel )
        return;
    const dc::Entry &e = m_Entries[indices.front()];
    if( !e.left )
        return;
    const auto [dir, name] = SplitParent(e.left->path);
    self.revealInPanel(true, m_LeftHost, AbsoluteDir(m_LeftPath, dir), name);
}

- (void)onCtxRevealRight:(id) [[maybe_unused]] _sender
{
    const auto indices = [self selectedEntryIndices];
    if( indices.size() != 1 || !self.revealInPanel )
        return;
    const dc::Entry &e = m_Entries[indices.front()];
    if( !e.right )
        return;
    const auto [dir, name] = SplitParent(e.right->path);
    self.revealInPanel(false, m_RightHost, AbsoluteDir(m_RightPath, dir), name);
}

- (void)onCtxCopyLeftPath:(id) [[maybe_unused]] _sender
{
    const auto indices = [self selectedEntryIndices];
    if( indices.size() != 1 )
        return;
    const dc::Entry &e = m_Entries[indices.front()];
    if( !e.left )
        return;
    NSString *const full = ToNS(m_LeftHost->MakePathVerbose(AbsoluteItemPath(m_LeftPath, e.left->path)));
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:full forType:NSPasteboardTypeString];
}

- (void)onCtxCopyRightPath:(id) [[maybe_unused]] _sender
{
    const auto indices = [self selectedEntryIndices];
    if( indices.size() != 1 )
        return;
    const dc::Entry &e = m_Entries[indices.front()];
    if( !e.right )
        return;
    NSString *const full = ToNS(m_RightHost->MakePathVerbose(AbsoluteItemPath(m_RightPath, e.right->path)));
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:full forType:NSPasteboardTypeString];
}

#pragma mark - Synchronization Execution

- (void)showMessage:(NSString *)_message details:(NSString *)_details
{
    NCAlert *const alert = [[NCAlert alloc] init];
    alert.messageText = _message;
    alert.informativeText = _details;
    [alert addButtonWithTitle:NSLocalizedString(@"OK", "")];
    [alert beginSheetModalForWindow:self.window
                  completionHandler:^([[maybe_unused]] NSModalResponse _response){
                  }];
}

- (void)onSynchronize:(id) [[maybe_unused]] _sender
{
    if( m_Closed || self.busy || !m_HasScanned )
        return;
    const std::vector<size_t> visible = [self visibleEntryIndices];
    const std::vector<size_t> selected = [self selectedEntryIndices];
    const dc::SyncStats stats = dc::ComputeSyncStats(m_Entries, m_Actions, visible);
    if( stats.TotalPendingActions() == 0 )
        return;

    m_ConfirmSheet = [[NCFolderSyncConfirmSheet alloc] initWithEntries:&m_Entries
                                                               actions:&m_Actions
                                                        visibleIndices:visible
                                                       selectedIndices:selected
                                                         leftPathLabel:ToNS(m_LeftHost->MakePathVerbose(m_LeftPath))
                                                        rightPathLabel:ToNS(m_RightHost->MakePathVerbose(m_RightPath))
                                                        supportsTrashL:m_LeftHost->IsNativeFS()
                                                        supportsTrashR:m_RightHost->IsNativeFS()
                                                         sizeFormatter:m_SizeFormatter];

    __weak NCDeepCompareWindowController *weak_self = self;
    [self.window beginSheet:m_ConfirmSheet.window
          completionHandler:^(NSModalResponse _response) {
            NCDeepCompareWindowController *const me = weak_self;
            if( !me )
                return;
            const SyncConfirmSelection sel = me->m_ConfirmSheet.selection;
            me->m_ConfirmSheet = nil;
            if( _response == NSModalResponseOK && !me->m_Closed )
                [me executeConfirmedSync:sel];
          }];
}

- (void)executeConfirmedSync:(const SyncConfirmSelection &)_sel
{
    if( m_Closed || self.busy )
        return;
    const std::vector<size_t> indices = _sel.only_selected ? [self selectedEntryIndices] : [self visibleEntryIndices];

    std::vector<PlannedDirCreate> dir_creates;
    std::map<std::pair<Direction, std::string>, size_t> dir_create_index;
    const auto ensure_dir = [&](Direction _dir, const std::string &_rel, std::optional<size_t> _entry_idx) {
        if( _rel.empty() )
            return;
        const auto [it, inserted] = dir_create_index.try_emplace({_dir, _rel}, dir_creates.size());
        if( inserted )
            dir_creates.push_back(PlannedDirCreate{.direction = _dir, .relative_dir = _rel, .entry_indices = {}});
        if( _entry_idx )
            dir_creates[it->second].entry_indices.push_back(*_entry_idx);
    };

    std::vector<PlannedCopy> copies;
    std::vector<PlannedDelete> deletes;

    for( const size_t idx : indices ) {
        if( idx >= m_Entries.size() )
            continue;
        const dc::Entry &e = m_Entries[idx];
        const dc::SyncAction act = m_Actions[idx];
        if( !dc::IsActionAllowed(e, act, m_LeftWritable, m_RightWritable) )
            continue;

        const auto add_copy = [&](Direction _dir) {
            const bool to_right = _dir == Direction::ToRight;
            const dc::Side &src = to_right ? *e.left : *e.right;
            const std::optional<dc::Side> &dst = to_right ? e.right : e.left;
            const auto [src_dir, src_name] = SplitParent(src.path);
            const std::string dst_dir = dst ? SplitParent(dst->path).first : e.other_side_dir;
            const std::string dst_name = dst ? SplitParent(dst->path).second : src_name;

            if( src.kind == dc::Kind::Folder && !dst ) {
                std::string full_rel = dst_dir;
                if( !full_rel.empty() )
                    full_rel += '/';
                full_rel += dst_name;
                ensure_dir(_dir, full_rel, idx);
                return;
            }
            if( !dst_dir.empty() )
                ensure_dir(_dir, dst_dir, std::nullopt);

            dc::ExistingItemPolicy policy = dc::ExistingItemPolicy::Skip;
            if( dst )
                policy = _sel.confirm_overwrites ? dc::ExistingItemPolicy::Ask : dc::ExistingItemPolicy::Overwrite;
            copies.push_back(PlannedCopy{
                .entry_index = idx,
                .direction = _dir,
                .policy = policy,
                .source_dir = src_dir,
                .destination_dir = dst_dir,
                .destination_name = dst_name,
                .source = src,
                .destination = dst,
            });
        };

        const auto add_delete = [&](bool _on_left) {
            const std::optional<dc::Side> &target = _on_left ? e.left : e.right;
            if( !target )
                return;
            const auto [parent, name] = SplitParent(target->path);
            (void)name;
            deletes.push_back(PlannedDelete{
                .entry_index = idx,
                .on_left = _on_left,
                .parent_dir = parent,
                .target = *target,
            });
        };

        switch( act ) {
            case dc::SyncAction::CopyToRight:
                if( _sel.copy_to_right )
                    add_copy(Direction::ToRight);
                break;
            case dc::SyncAction::CopyToLeft:
                if( _sel.copy_to_left )
                    add_copy(Direction::ToLeft);
                break;
            case dc::SyncAction::DeleteRight:
                if( _sel.delete_right )
                    add_delete(false);
                break;
            case dc::SyncAction::DeleteLeft:
                if( _sel.delete_left )
                    add_delete(true);
                break;
            case dc::SyncAction::DeleteBoth:
                if( _sel.delete_left )
                    add_delete(true);
                if( _sel.delete_right )
                    add_delete(false);
                break;
            case dc::SyncAction::None:
                break;
        }
    }

    if( dir_creates.empty() && copies.empty() && deletes.empty() )
        return;

    m_Preparing = true;
    m_ShowScanSummary = false;
    m_PendingDeletionsCleanup.clear();
    [m_Spinner startAnimation:self];
    m_StatusLeft.stringValue = NSLocalizedString(@"Preparing synchronization…", "Synchronize Folders: status");
    [self updateStatusAndControls];

    __weak NCDeepCompareWindowController *weak_self = self;
    const auto scan = m_Scan;
    dispatch_to_background([weak_self,
                            scan,
                            dir_creates = std::move(dir_creates),
                            copies = std::move(copies),
                            deletes = std::move(deletes),
                            use_trash = _sel.use_trash,
                            case_insensitive = m_CaseInsensitive,
                            left_host = m_LeftHost,
                            left_path = m_LeftPath,
                            right_host = m_RightHost,
                            right_path = m_RightPath] {
        const VFSCancelChecker cancel = [scan] { return scan && scan->cancelled.load(); };
        std::vector<SyncJob> jobs;
        std::vector<std::string> changed;

        std::set<std::pair<bool, std::string>> planned_created_dirs;
        for( const PlannedDirCreate &dc_item : dir_creates ) {
            if( cancel() || !changed.empty() )
                break;
            const bool to_right = dc_item.direction == Direction::ToRight;
            const VFSHostPtr &host = to_right ? right_host : left_host;
            const std::string &root = to_right ? right_path : left_path;
            const auto &identity = to_right ? scan->right_root : scan->left_root;
            const std::string abs_root = AbsoluteDir(root, {});
            const std::string abs_dir = AbsoluteDir(root, dc_item.relative_dir);

            if( !dc::TargetPathIsSafeForCreation(*host, abs_root, identity, abs_dir, cancel) ) {
                changed.push_back(dc_item.relative_dir);
                break;
            }
            const auto st = host->Stat(abs_dir, VFSFlags::F_NoFollow | VFSFlags::F_ForceRefresh, cancel);
            if( st ) {
                if( !S_ISDIR(st->mode) ) {
                    changed.push_back(dc_item.relative_dir);
                    break;
                }
                continue;
            }
            planned_created_dirs.emplace(to_right, dc_item.relative_dir);
            SyncJob job;
            job.kind = SyncJob::Kind::CreateDir;
            job.dir_direction = dc_item.direction;
            job.dir_relative = dc_item.relative_dir;
            job.dir_root = abs_root;
            job.dir_root_identity = identity;
            job.dir_host = host;
            job.dir_entry_indices = dc_item.entry_indices;
            jobs.push_back(std::move(job));
        }

        std::map<std::pair<bool, std::string>, std::shared_ptr<const dc::FolderSnapshot>> snapshots;
        const auto fetch_existing = [&](bool _left, const std::string &_relative_dir) {
            const auto [it, inserted] = snapshots.try_emplace({_left, _relative_dir});
            if( inserted ) {
                const VFSHostPtr &host = _left ? left_host : right_host;
                const std::string &base = _left ? left_path : right_path;
                const std::string abs_root = AbsoluteDir(base, {});
                const std::string abs_dir = AbsoluteDir(base, _relative_dir);
                const auto &identity = _left ? scan->left_root : scan->right_root;
                if( dc::CopyDirectoryIsSafe(*host, abs_root, identity, abs_dir, cancel) )
                    it->second = FetchSnapshot(host, abs_dir, case_insensitive, cancel);
            }
            return it->second;
        };

        using CopyKey = std::tuple<Direction, dc::ExistingItemPolicy, std::string, std::string>;
        std::map<CopyKey, std::vector<const PlannedCopy *>> copy_groups;
        for( const PlannedCopy &p : copies )
            copy_groups[{p.direction, p.policy, p.source_dir, p.destination_dir}].push_back(&p);

        for( const auto &[key, group_items] : copy_groups ) {
            if( cancel() || !changed.empty() )
                break;
            const auto &[direction, policy, source_dir, destination_dir] = key;
            const bool to_right = direction == Direction::ToRight;
            const auto source_folder = fetch_existing(to_right, source_dir);
            if( !source_folder ) {
                changed.push_back(source_dir.empty() ? std::string("/") : source_dir);
                break;
            }
            const bool dest_will_be_created = planned_created_dirs.contains({to_right, destination_dir});
            std::shared_ptr<const dc::FolderSnapshot> dest_folder;
            if( !dest_will_be_created ) {
                dest_folder = fetch_existing(!to_right, destination_dir);
                if( !dest_folder ) {
                    changed.push_back(destination_dir.empty() ? std::string("/") : destination_dir);
                    break;
                }
            }

            SyncJob job;
            job.kind = SyncJob::Kind::Copy;
            job.copy_source = AbsoluteDir(to_right ? left_path : right_path, source_dir);
            job.copy_source_root = AbsoluteDir(to_right ? left_path : right_path, {});
            job.copy_source_identity = to_right ? scan->left_root : scan->right_root;
            job.copy_source_host = to_right ? left_host : right_host;
            job.copy_destination = AbsoluteDir(to_right ? right_path : left_path, destination_dir);
            job.copy_destination_root = AbsoluteDir(to_right ? right_path : left_path, {});
            job.copy_destination_identity = to_right ? scan->right_root : scan->left_root;
            job.copy_destination_host = to_right ? right_host : left_host;
            job.copy_policy = policy;
            job.copy_plan.reserve(group_items.size());
            for( const PlannedCopy *p : group_items )
                job.copy_plan.push_back(*p);

            auto checked = dest_folder ? CheckCopyJob(job, *source_folder, *dest_folder)
                                       : CheckCopySourcesOnly(job, *source_folder);
            if( !checked ) {
                changed.push_back(std::move(checked.error()));
                break;
            }
            job.copy_items = std::move(*checked);
            jobs.push_back(std::move(job));
        }

        using DelKey = std::pair<bool, std::string>;
        std::map<DelKey, std::vector<const PlannedDelete *>> del_groups;
        for( const PlannedDelete &p : deletes )
            del_groups[{p.on_left, p.parent_dir}].push_back(&p);

        std::vector<std::pair<DelKey, std::vector<const PlannedDelete *>>> ordered_del_groups(del_groups.begin(),
                                                                                              del_groups.end());
        std::ranges::sort(ordered_del_groups, [](const auto &_a, const auto &_b) {
            const size_t da = PathDepth(_a.first.second);
            const size_t db = PathDepth(_b.first.second);
            if( da != db )
                return da > db;
            return _a.first < _b.first;
        });

        for( const auto &[key, group_items] : ordered_del_groups ) {
            if( cancel() || !changed.empty() )
                break;
            const auto &[on_left, parent_dir] = key;
            const auto folder = fetch_existing(on_left, parent_dir);
            if( !folder ) {
                changed.push_back(parent_dir.empty() ? std::string("/") : parent_dir);
                break;
            }
            SyncJob job;
            job.kind = SyncJob::Kind::Delete;
            job.delete_on_left = on_left;
            job.delete_use_trash = use_trash && (on_left ? left_host->IsNativeFS() : right_host->IsNativeFS());
            job.delete_dir = AbsoluteDir(on_left ? left_path : right_path, parent_dir);
            job.delete_root = AbsoluteDir(on_left ? left_path : right_path, {});
            job.delete_root_identity = on_left ? scan->left_root : scan->right_root;
            job.delete_host = on_left ? left_host : right_host;
            job.delete_plan.reserve(group_items.size());
            for( const PlannedDelete *p : group_items )
                job.delete_plan.push_back(*p);

            auto checked = CheckDeleteJob(job, *folder);
            if( !checked ) {
                changed.push_back(std::move(checked.error()));
                break;
            }
            jobs.push_back(std::move(job));
        }

        dispatch_to_main_queue([weak_self, jobs = std::move(jobs), changed = std::move(changed)]() mutable {
            if( NCDeepCompareWindowController *const me = weak_self )
                [me runPreparedJobs:std::move(jobs) changed:changed];
        });
    });
}

- (void)runPreparedJobs:(std::vector<SyncJob>)_jobs changed:(const std::vector<std::string> &)_changed
{
    m_Preparing = false;
    [m_Spinner stopAnimation:self];
    if( m_Closed ) {
        m_KeepAlive = nil;
        return;
    }
    if( m_Scan && m_Scan->cancelled ) {
        m_StatusLeft.stringValue = NSLocalizedString(@"Synchronization was cancelled", "Synchronize Folders: status");
        [self updateStatusAndControls];
        return;
    }
    if( !_changed.empty() ) {
        m_StatusLeft.stringValue = NSLocalizedString(@"Nothing was synchronized", "Synchronize Folders: status");
        [self updateStatusAndControls];
        [self showMessage:NSLocalizedString(@"The folders changed since the comparison", "Synchronize Folders: alert")
                  details:[NSString stringWithFormat:NSLocalizedString(
                                                         @"Nothing was changed. Click Compare and try again.\nFirst "
                                                         @"changed item: %@",
                                                         "Synchronize Folders: alert"),
                                                     ToNS(_changed.front())]];
        return;
    }
    if( _jobs.empty() ) {
        m_StatusLeft.stringValue = NSLocalizedString(@"Nothing to synchronize", "Synchronize Folders: status");
        [self updateStatusAndControls];
        return;
    }

    m_QueuedJobs.clear();
    for( auto &j : _jobs )
        m_QueuedJobs.push_back(std::move(j));

    m_SyncRunning = true;
    m_StatusLeft.stringValue = NSLocalizedString(@"Synchronizing…", "Synchronize Folders: status");
    [m_Spinner startAnimation:self];
    [self updateStatusAndControls];
    [self startNextJob:true];
}

- (void)startNextJob:(bool)_first
{
    if( m_QueuedJobs.empty() ) {
        [self finishSyncQueue:false changed:{}];
        return;
    }
    if( !self.enqueueOperation ) {
        m_QueuedJobs.clear();
        [self finishSyncQueue:false changed:{}];
        [self showMessage:NSLocalizedString(@"Synchronization could not be started", "Synchronize Folders: alert")
                  details:NSLocalizedString(@"The main window of these panels is no longer available.",
                                            "Synchronize Folders: alert")];
        return;
    }

    SyncJob job = std::move(m_QueuedJobs.front());
    m_QueuedJobs.pop_front();

    if( job.kind == SyncJob::Kind::CreateDir ) {
        const auto op = std::make_shared<ops::DirectoryCreation>(job.dir_relative, job.dir_root, *job.dir_host);
        m_ActiveJob = std::move(job);
        [self enqueueAndObserveOperation:op first:_first changedOut:std::make_shared<std::string>()];
        return;
    }

    if( job.kind == SyncJob::Kind::Copy ) {
        auto opts = panel::MakeDefaultFileCopyOptions();
        opts.exist_behavior = ToExistBehavior(job.copy_policy);
        auto items = std::move(job.copy_items);
        const auto op =
            std::make_shared<ops::Copying>(std::move(items), job.copy_destination, job.copy_destination_host, opts);
        const auto changed = std::make_shared<std::string>();

        SyncJob check_job = job;
        m_ActiveJob = std::move(job);

        op->SetPreflight([check_job = std::move(check_job), changed, case_insensitive = m_CaseInsensitive](
                             const VFSCancelChecker &_cancel) {
            const auto snapshot = [&](const VFSHostPtr &_host,
                                      const std::string &_root,
                                      const std::optional<dc::CopyRootIdentity> &_identity,
                                      const std::string &_path) {
                if( !dc::CopyDirectoryIsSafe(*_host, _root, _identity, _path, _cancel) )
                    return std::shared_ptr<const dc::FolderSnapshot>{};
                return FetchSnapshot(_host, _path, case_insensitive, _cancel);
            };
            const auto source = snapshot(check_job.copy_source_host,
                                         check_job.copy_source_root,
                                         check_job.copy_source_identity,
                                         check_job.copy_source);
            const auto destination = source ? snapshot(check_job.copy_destination_host,
                                                       check_job.copy_destination_root,
                                                       check_job.copy_destination_identity,
                                                       check_job.copy_destination)
                                            : nullptr;
            if( _cancel() )
                return false;
            auto checked = source && destination
                               ? CheckCopyJob(check_job, *source, *destination)
                               : std::unexpected(!source ? check_job.copy_source : check_job.copy_destination);
            if( !checked )
                *changed = std::move(checked.error());
            return checked.has_value();
        });
        [self enqueueAndObserveOperation:op first:_first changedOut:changed];
        return;
    }

    const auto scan = m_Scan;
    __weak NCDeepCompareWindowController *weak_self = self;
    dispatch_to_background(
        [weak_self, scan, job = std::move(job), first = _first, case_insensitive = m_CaseInsensitive]() mutable {
            const VFSCancelChecker cancel = [scan] { return scan && scan->cancelled.load(); };
            std::expected<std::vector<VFSListingItem>, std::string> checked = std::unexpected(job.delete_dir);
            if( dc::CopyDirectoryIsSafe(
                    *job.delete_host, job.delete_root, job.delete_root_identity, job.delete_dir, cancel) ) {
                if( const auto snap = FetchSnapshot(job.delete_host, job.delete_dir, case_insensitive, cancel) )
                    checked = CheckDeleteJob(job, *snap);
            }
            dispatch_to_main_queue([weak_self, job = std::move(job), checked = std::move(checked), first]() mutable {
                NCDeepCompareWindowController *const me = weak_self;
                if( !me )
                    return;
                if( me->m_Closed ) {
                    me->m_QueuedJobs.clear();
                    me->m_KeepAlive = nil;
                    return;
                }
                if( !checked ) {
                    me->m_QueuedJobs.clear();
                    [me finishSyncQueue:true changed:checked.error()];
                    return;
                }
                const ops::DeletionOptions del_opts(job.delete_use_trash ? ops::DeletionType::Trash
                                                                         : ops::DeletionType::Permanent);
                const auto op = std::make_shared<ops::Deletion>(std::move(*checked), del_opts);
                me->m_ActiveJob = std::move(job);
                [me enqueueAndObserveOperation:op first:first changedOut:std::make_shared<std::string>()];
            });
        });
}

- (void)enqueueAndObserveOperation:(const std::shared_ptr<ops::Operation> &)_op
                             first:(bool)_first
                        changedOut:(const std::shared_ptr<std::string> &)_changed
{
    __weak NCDeepCompareWindowController *weak_self = self;
    const auto reported = std::make_shared<bool>(false);
    const auto observe = [&](uint64_t _what, bool _stopped) {
        _op->ObserveUnticketed(_what, [weak_self, _stopped, reported, _changed] {
            dispatch_to_main_queue([weak_self, _stopped, reported, _changed] {
                if( *reported )
                    return;
                *reported = true;
                if( NCDeepCompareWindowController *const me = weak_self )
                    [me activeOperationFinished:_stopped changed:*_changed];
            });
        });
    };
    observe(ops::Operation::NotifyAboutCompletion, false);
    observe(ops::Operation::NotifyAboutStop, true);

    if( !self.enqueueOperation(_op, _first) ) {
        m_ActiveJob.reset();
        m_QueuedJobs.clear();
        [self finishSyncQueue:false changed:{}];
        [self showMessage:NSLocalizedString(@"Synchronization could not be started", "Synchronize Folders: alert")
                  details:NSLocalizedString(@"The main window of these panels is no longer available.",
                                            "Synchronize Folders: alert")];
        return;
    }
    ++m_PendingOperations;
}

- (void)applyCompletedJobInPlace:(const SyncJob &)_job
{
    if( _job.kind == SyncJob::Kind::CreateDir ) {
        for( const size_t idx : _job.dir_entry_indices ) {
            if( idx >= m_Entries.size() )
                continue;
            dc::Entry &e = m_Entries[idx];
            if( _job.dir_direction == Direction::ToRight && e.left ) {
                dc::Side mirrored = *e.left;
                mirrored.path = _job.dir_relative;
                e.right = std::move(mirrored);
            }
            else if( _job.dir_direction == Direction::ToLeft && e.right ) {
                dc::Side mirrored = *e.right;
                mirrored.path = _job.dir_relative;
                e.left = std::move(mirrored);
            }
            e.difference = dc::Difference::Same;
            m_Actions[idx] = dc::SyncAction::None;
        }
        return;
    }

    if( _job.kind == SyncJob::Kind::Copy ) {
        for( const PlannedCopy &p : _job.copy_plan ) {
            if( p.entry_index >= m_Entries.size() )
                continue;
            dc::Entry &e = m_Entries[p.entry_index];
            const std::string dst_rel =
                p.destination_dir.empty() ? p.destination_name : p.destination_dir + "/" + p.destination_name;
            if( p.direction == Direction::ToRight && e.left ) {
                dc::Side mirrored = *e.left;
                mirrored.path = dst_rel;
                e.right = std::move(mirrored);
            }
            else if( p.direction == Direction::ToLeft && e.right ) {
                dc::Side mirrored = *e.right;
                mirrored.path = dst_rel;
                e.left = std::move(mirrored);
            }
            e.difference = dc::Difference::Same;
            m_Actions[p.entry_index] = dc::SyncAction::None;
        }
        return;
    }

    if( _job.kind == SyncJob::Kind::Delete ) {
        for( const PlannedDelete &p : _job.delete_plan ) {
            if( p.entry_index >= m_Entries.size() )
                continue;
            dc::Entry &e = m_Entries[p.entry_index];
            if( p.on_left )
                e.left.reset();
            else
                e.right.reset();

            if( !e.left && !e.right ) {
                m_PendingDeletionsCleanup.push_back(p.entry_index);
                m_Actions[p.entry_index] = dc::SyncAction::None;
            }
            else if( e.left ) {
                e.difference = dc::Difference::LeftOnly;
                m_Actions[p.entry_index] = dc::SyncAction::None;
            }
            else if( e.right ) {
                e.difference = dc::Difference::RightOnly;
                m_Actions[p.entry_index] = dc::SyncAction::None;
            }
        }
    }
}

- (void)compactDeletedEntries
{
    if( m_PendingDeletionsCleanup.empty() )
        return;
    std::unordered_set<size_t> to_remove(m_PendingDeletionsCleanup.begin(), m_PendingDeletionsCleanup.end());
    m_PendingDeletionsCleanup.clear();

    std::vector<dc::Entry> kept_entries;
    std::vector<dc::SyncAction> kept_actions;
    kept_entries.reserve(m_Entries.size());
    kept_actions.reserve(m_Actions.size());
    for( size_t i = 0; i < m_Entries.size(); ++i ) {
        if( !to_remove.contains(i) ) {
            kept_entries.push_back(std::move(m_Entries[i]));
            kept_actions.push_back(m_Actions[i]);
        }
    }
    m_Entries = std::move(kept_entries);
    m_Actions = std::move(kept_actions);
}

- (void)activeOperationFinished:(bool)_stopped changed:(const std::string &)_changed
{
    if( m_PendingOperations > 0 )
        --m_PendingOperations;
    if( m_PendingOperations > 0 )
        return;

    if( !_stopped && m_ActiveJob )
        [self applyCompletedJobInPlace:*m_ActiveJob];
    m_ActiveJob.reset();

    if( _stopped ) {
        m_QueuedJobs.clear();
        [self finishSyncQueue:true changed:_changed];
        return;
    }

    if( !m_QueuedJobs.empty() ) {
        [self startNextJob:false];
        return;
    }
    [self finishSyncQueue:false changed:{}];
}

- (void)finishSyncQueue:(bool)_stopped changed:(const std::string &)_changed
{
    m_SyncRunning = false;
    [m_Spinner stopAnimation:self];
    if( m_Closed ) {
        m_KeepAlive = nil;
        return;
    }
    [self compactDeletedEntries];
    [self rebuildDisplayRows];

    if( _stopped ) {
        m_ShowScanSummary = false;
        m_StatusLeft.stringValue = NSLocalizedString(
            @"Synchronization was stopped. Click Compare to verify the current state.", "Synchronize Folders: status");
        if( !_changed.empty() ) {
            [self
                showMessage:NSLocalizedString(@"The folders changed before synchronizing", "Synchronize Folders: alert")
                    details:[NSString stringWithFormat:NSLocalizedString(@"First changed item: %@",
                                                                         "Synchronize Folders: alert"),
                                                       ToNS(_changed)]];
        }
    }
    else {
        m_ShowScanSummary = true;
    }
    [self updateStatusAndControls];
    if( !_stopped ) {
        m_StatusLeft.stringValue =
            [NSString stringWithFormat:@"%@  ·  %@",
                                       NSLocalizedString(@"Synchronization completed", "Synchronize Folders: status"),
                                       m_StatusLeft.stringValue];
    }
}

@end
