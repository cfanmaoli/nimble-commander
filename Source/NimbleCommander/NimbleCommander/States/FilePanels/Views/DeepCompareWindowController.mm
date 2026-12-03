// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#include "DeepCompareWindowController.h"
#include "../PanelAux.h"
#include <Base/dispatch_cpp.h>
#include <NimbleCommander/Core/Alert.h>
#include <Operations/Copying.h>
#include <Panel/DeepFolderComparison.h>
#include <Utility/StringExtras.h>
#include <atomic>
#include <chrono>
#include <deque>
#include <map>
#include <string_view>
#include <tuple>
#include <vector>

using namespace nc;
namespace dc = nc::panel::deep_compare;

namespace {

enum class Direction : uint8_t {
    ToRight,
    ToLeft
};

// One planned copy: an item of the source side and the relative folder on the destination side it goes to.
struct PlannedCopy {
    Direction direction;
    dc::ExistingItemPolicy policy;
    std::string source_dir;              // relative, source side spelling
    std::string destination_dir;         // relative, destination side spelling
    std::string destination_name;        // the item's name at the destination
    dc::Side source;                     // the source item as the comparison saw it
    std::optional<dc::Side> destination; // the destination item as the comparison saw it, if there was one
};

// One copy operation: items of one source folder copied into one destination folder with one policy.
struct CopyJob {
    std::vector<PlannedCopy> plan;
    std::vector<VFSListingItem> items;
    std::string source;
    std::string source_root;
    std::optional<dc::CopyRootIdentity> source_identity;
    VFSHostPtr source_host;
    std::string destination;
    std::string destination_root;
    std::optional<dc::CopyRootIdentity> destination_identity;
    VFSHostPtr destination_host;
    dc::ExistingItemPolicy policy;
};

std::expected<std::vector<VFSListingItem>, std::string>
CheckCopyJob(const CopyJob &_job, const dc::FolderSnapshot &_source, const dc::FolderSnapshot &_destination)
{
    std::vector<VFSListingItem> items;
    items.reserve(_job.plan.size());
    for( const PlannedCopy &p : _job.plan ) {
        const auto index = dc::StillAsCompared(_source, p.source, _destination, p.destination, p.destination_name);
        if( !index )
            return std::unexpected(p.source.path);
        items.emplace_back(_source.ListingPtr(), *index);
    }
    return items;
}

std::shared_ptr<const dc::FolderSnapshot> FetchSnapshot(const VFSHostPtr &_host,
                                                        const std::string &_path,
                                                        bool _case_insensitive,
                                                        const VFSCancelChecker &_cancel)
{
    auto listing = _host->FetchDirectoryListing(_path, VFSFlags::F_NoDotDot | VFSFlags::F_ForceRefresh, _cancel);
    return listing ? std::make_shared<const dc::FolderSnapshot>(*listing, _case_insensitive) : nullptr;
}

// Shared between the window and its background work, so that closing the window stops a running scan.
struct ScanState {
    std::atomic_bool cancelled{false};
    std::atomic<int64_t> last_progress_ms{0};
    std::optional<dc::CopyRootIdentity> left_root;
    std::optional<dc::CopyRootIdentity> right_root;
};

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

ops::CopyingOptions::ExistBehavior ToExistBehavior(dc::ExistingItemPolicy _policy)
{
    switch( _policy ) {
        case dc::ExistingItemPolicy::Skip:
            return ops::CopyingOptions::ExistBehavior::SkipAll;
        case dc::ExistingItemPolicy::ReplaceIfOlder:
            return ops::CopyingOptions::ExistBehavior::OverwriteOld;
        case dc::ExistingItemPolicy::Ask:
            return ops::CopyingOptions::ExistBehavior::Ask;
    }
    return ops::CopyingOptions::ExistBehavior::Ask;
}

NSString *ToNS(const std::string &_s)
{
    return [NSString stringWithUTF8StdStringFallback:_s];
}

NSString *DescribeDifference(dc::Difference _difference)
{
    switch( _difference ) {
        case dc::Difference::LeftOnly:
            return NSLocalizedString(@"Only left", "Compare Folders in Detail: status of an item");
        case dc::Difference::RightOnly:
            return NSLocalizedString(@"Only right", "Compare Folders in Detail: status of an item");
        case dc::Difference::LeftNewer:
            return NSLocalizedString(@"Newer left", "Compare Folders in Detail: status of an item");
        case dc::Difference::RightNewer:
            return NSLocalizedString(@"Newer right", "Compare Folders in Detail: status of an item");
        case dc::Difference::SizeDiffers:
            return NSLocalizedString(@"Different size", "Compare Folders in Detail: status of an item");
        case dc::Difference::ContentDiffers:
            return NSLocalizedString(@"Different content", "Compare Folders in Detail: status of an item");
        case dc::Difference::LinkDiffers:
            return NSLocalizedString(@"Different link target", "Compare Folders in Detail: status of an item");
        case dc::Difference::TypeDiffers:
            return NSLocalizedString(@"Different kind", "Compare Folders in Detail: status of an item");
        case dc::Difference::NameClash:
            return NSLocalizedString(@"Name clash", "Compare Folders in Detail: status of an item");
        case dc::Difference::Unreadable:
            return NSLocalizedString(@"Unreadable", "Compare Folders in Detail: status of an item");
        case dc::Difference::Same:
            return NSLocalizedString(@"Same", "Compare Folders in Detail: status of an item");
    }
    return @"";
}

NSColor *ColorForDifference(dc::Difference _difference)
{
    switch( _difference ) {
        case dc::Difference::LeftOnly:
        case dc::Difference::RightOnly:
            return NSColor.systemRedColor;
        case dc::Difference::LeftNewer:
        case dc::Difference::RightNewer:
            return NSColor.systemGreenColor;
        case dc::Difference::Same:
            return NSColor.secondaryLabelColor;
        default:
            return NSColor.systemOrangeColor;
    }
}

// Where an entry comes from and goes to when copied in _direction.
PlannedCopy Plan(const dc::Entry &_entry, Direction _direction)
{
    const bool to_right = _direction == Direction::ToRight;
    const dc::Side &source = to_right ? *_entry.left : *_entry.right;
    const auto [source_dir, source_name] = SplitParent(source.path);
    const std::optional<dc::Side> &destination = to_right ? _entry.right : _entry.left;
    const std::string destination_dir = destination ? SplitParent(destination->path).first : _entry.other_side_dir;
    return PlannedCopy{.direction = _direction,
                       .policy = dc::PolicyForCopy(_entry.difference),
                       .source_dir = source_dir,
                       .destination_dir = destination_dir,
                       .destination_name = destination ? SplitParent(destination->path).second : source_name,
                       .source = source,
                       .destination = destination};
}

// Whether an entry can be copied in _direction at all. Special files aren't copied by the copy operation, and
// a pair whose names differ in case or Unicode form would be copied as a second item next to the existing one on
// a case-sensitive destination instead of replacing it.
bool CanCopy(const dc::Entry &_entry, Direction _direction)
{
    const bool to_right = _direction == Direction::ToRight;
    const std::optional<dc::Side> &source = to_right ? _entry.left : _entry.right;
    const std::optional<dc::Side> &destination = to_right ? _entry.right : _entry.left;
    if( !source || source->kind == dc::Kind::Special )
        return false;
    if( destination && SplitParent(destination->path).second != SplitParent(source->path).second )
        return false;
    return true;
}

} // namespace

// A table cell whose text switches to the selection's contrasting colour on emphasized (selected) rows.
@interface NCDeepCompareCellView : NSTableCellView
@property(nonatomic, strong) NSColor *normalColor;
@end

@implementation NCDeepCompareCellView
@synthesize normalColor;
- (void)setBackgroundStyle:(NSBackgroundStyle)_style
{
    [super setBackgroundStyle:_style];
    self.textField.textColor =
        _style == NSBackgroundStyleEmphasized ? NSColor.alternateSelectedControlTextColor : self.normalColor;
}
@end

@interface NCDeepCompareWindowController () <NSTableViewDataSource, NSTableViewDelegate>
@end

@implementation NCDeepCompareWindowController {
    VFSHostPtr m_LeftHost;
    VFSHostPtr m_RightHost;
    std::string m_LeftPath;
    std::string m_RightPath;
    bool m_CaseInsensitive;
    bool m_LeftWritable;
    bool m_RightWritable;
    std::vector<dc::Entry> m_Entries; // everything the last scan found, including identical items
    std::vector<size_t> m_Visible;    // indices into m_Entries shown in the table
    std::shared_ptr<ScanState> m_Scan;
    bool m_Scanning;
    bool m_Preparing;
    int m_PendingOperations;
    std::deque<CopyJob> m_QueuedJobs; // copies run one after another, so that they never write to one place at once
    bool m_ShowScanSummary;           // the status line may instead show a failure or a stopped copy
    bool m_Closed;                    // the window was closed: start nothing new
    NCDeepCompareWindowController *m_KeepAlive; // nothing else owns the window while it is shown

    NSTableView *m_Table;
    NSTextField *m_Status;
    NSProgressIndicator *m_Spinner;
    NSButton *m_CompareContents;
    NSButton *m_ShowIdentical;
    NSButton *m_Rescan;
    NSButton *m_CopyRight;
    NSButton *m_CopyLeft;
    NSButton *m_Sync;
    NSDateFormatter *m_DateFormatter;
    NSByteCountFormatter *m_SizeFormatter;
}

@synthesize enqueueOperation;

- (instancetype)initWithLeftHost:(VFSHostPtr)_left_host
                        leftPath:(std::string)_left_path
                       rightHost:(VFSHostPtr)_right_host
                       rightPath:(std::string)_right_path
{
    NSWindow *const window =
        [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 900, 560)
                                    styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                              NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable
                                      backing:NSBackingStoreBuffered
                                        defer:true];
    window.minSize = NSMakeSize(720, 380);
    window.releasedWhenClosed = false;
    window.title = NSLocalizedString(@"Compare Folders in Detail", "Compare Folders in Detail: window title");
    self = [super initWithWindow:window];
    if( !self )
        return nil;
    window.delegate = self;
    m_LeftHost = std::move(_left_host);
    m_RightHost = std::move(_right_host);
    m_LeftPath = std::move(_left_path);
    m_RightPath = std::move(_right_path);
    // If either side folds case (the macOS default), "Report.txt" and "report.txt" are the same item.
    m_CaseInsensitive =
        !m_LeftHost->IsCaseSensitiveAtPath(m_LeftPath) || !m_RightHost->IsCaseSensitiveAtPath(m_RightPath);
    m_LeftWritable = m_LeftHost->IsWritable();
    m_RightWritable = m_RightHost->IsWritable();
    m_Scanning = false;
    m_Preparing = false;
    m_PendingOperations = 0;
    m_ShowScanSummary = false;
    m_Closed = false;
    m_DateFormatter = [[NSDateFormatter alloc] init];
    m_DateFormatter.dateStyle = NSDateFormatterShortStyle;
    m_DateFormatter.timeStyle = NSDateFormatterShortStyle;
    m_SizeFormatter = [[NSByteCountFormatter alloc] init];
    m_SizeFormatter.countStyle = NSByteCountFormatterCountStyleFile;
    [self buildInterface];
    return self;
}

- (void)dealloc
{
    if( m_Scan )
        m_Scan->cancelled = true;
}

#pragma mark - Interface

- (NSButton *)button:(NSString *)_title action:(SEL)_action
{
    NSButton *const b = [NSButton buttonWithTitle:_title target:self action:_action];
    b.translatesAutoresizingMaskIntoConstraints = false;
    return b;
}

- (NSButton *)checkbox:(NSString *)_title action:(SEL)_action
{
    NSButton *const b = [NSButton checkboxWithTitle:_title target:self action:_action];
    b.translatesAutoresizingMaskIntoConstraints = false;
    return b;
}

// A label that gives way (truncating in the middle) instead of widening the window.
- (NSTextField *)label:(NSString *)_text
{
    NSTextField *const l = [NSTextField labelWithString:_text];
    l.translatesAutoresizingMaskIntoConstraints = false;
    l.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [l setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                forOrientation:NSLayoutConstraintOrientationHorizontal];
    return l;
}

- (void)addColumn:(NSString *)_identifier title:(NSString *)_title width:(double)_width
{
    NSTableColumn *const column = [[NSTableColumn alloc] initWithIdentifier:_identifier];
    column.title = _title;
    column.width = _width;
    column.minWidth = 60;
    [m_Table addTableColumn:column];
}

- (void)buildInterface
{
    NSView *const content = self.window.contentView;

    NSTextField *const left_label =
        [self label:[NSString stringWithFormat:NSLocalizedString(@"Left: %@", "Compare Folders in Detail: left folder"),
                                               ToNS(m_LeftHost->MakePathVerbose(m_LeftPath))]];
    NSTextField *const right_label = [self
        label:[NSString stringWithFormat:NSLocalizedString(@"Right: %@", "Compare Folders in Detail: right folder"),
                                         ToNS(m_RightHost->MakePathVerbose(m_RightPath))]];

    m_CompareContents = [self checkbox:NSLocalizedString(@"Also compare contents of files with equal date and size",
                                                         "Compare Folders in Detail: option")
                                action:@selector(onRescan:)];
    m_ShowIdentical = [self checkbox:NSLocalizedString(@"Show identical items", "Compare Folders in Detail: option")
                              action:@selector(onShowIdentical:)];
    m_Rescan = [self button:NSLocalizedString(@"Rescan", "Compare Folders in Detail: button")
                     action:@selector(onRescan:)];
    m_Spinner = [[NSProgressIndicator alloc] init];
    m_Spinner.translatesAutoresizingMaskIntoConstraints = false;
    m_Spinner.style = NSProgressIndicatorStyleSpinning;
    m_Spinner.controlSize = NSControlSizeSmall;
    m_Spinner.displayedWhenStopped = false;
    m_Spinner.accessibilityLabel = NSLocalizedString(@"Working", "Compare Folders in Detail: spinner");
    m_Status = [self label:@""];

    m_Table = [[NSTableView alloc] init];
    m_Table.allowsMultipleSelection = true;
    m_Table.usesAlternatingRowBackgroundColors = true;
    m_Table.dataSource = self;
    m_Table.delegate = self;
    m_Table.accessibilityLabel = NSLocalizedString(@"Differences", "Compare Folders in Detail: table");
    [self addColumn:@"status" title:NSLocalizedString(@"Status", "Compare Folders in Detail: column") width:130];
    [self addColumn:@"path" title:NSLocalizedString(@"Path", "Compare Folders in Detail: column") width:340];
    [self addColumn:@"left" title:NSLocalizedString(@"Left", "Compare Folders in Detail: column") width:180];
    [self addColumn:@"right" title:NSLocalizedString(@"Right", "Compare Folders in Detail: column") width:180];
    NSScrollView *const scroll = [[NSScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = false;
    scroll.documentView = m_Table;
    scroll.hasVerticalScroller = true;
    scroll.hasHorizontalScroller = true;
    scroll.autohidesScrollers = true;
    scroll.borderType = NSBezelBorder;

    m_CopyRight = [self button:NSLocalizedString(@"Copy to Right →", "Compare Folders in Detail: button")
                        action:@selector(onCopyToRight:)];
    m_CopyLeft = [self button:NSLocalizedString(@"← Copy to Left", "Compare Folders in Detail: button")
                       action:@selector(onCopyToLeft:)];
    m_Sync = [self button:NSLocalizedString(@"Sync Both Ways", "Compare Folders in Detail: button")
                   action:@selector(onSyncBothWays:)];
    NSButton *const close = [self button:NSLocalizedString(@"Close", "Compare Folders in Detail: button")
                                  action:@selector(onClose:)];
    close.keyEquivalent = @"\e";
    NSTextField *const hint = [self label:NSLocalizedString(@"The copy buttons act on the selected rows, or on all "
                                                            @"listed rows if none is selected.",
                                                            "Compare Folders in Detail: hint")];
    hint.textColor = NSColor.secondaryLabelColor;
    hint.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];

    for( NSView *v in @[
             left_label,
             right_label,
             m_CompareContents,
             m_ShowIdentical,
             m_Rescan,
             m_Spinner,
             m_Status,
             scroll,
             hint,
             m_CopyRight,
             m_CopyLeft,
             m_Sync,
             close
         ] )
        [content addSubview:v];

    const auto views = NSDictionaryOfVariableBindings(left_label,
                                                      right_label,
                                                      scroll,
                                                      hint,
                                                      close,
                                                      m_CompareContents,
                                                      m_ShowIdentical,
                                                      m_Rescan,
                                                      m_Spinner,
                                                      m_Status,
                                                      m_CopyRight,
                                                      m_CopyLeft,
                                                      m_Sync);
    const auto add = [&](NSString *_format) {
        [content addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:_format
                                                                        options:0
                                                                        metrics:nil
                                                                          views:views]];
    };
    add(@"|-[left_label]-|");
    add(@"|-[right_label]-|");
    add(@"|-[m_CompareContents]-[m_ShowIdentical]-(>=8)-[m_Rescan]-|");
    add(@"|-[m_Spinner]-[m_Status]-|");
    add(@"|-[scroll]-|");
    add(@"|-[hint]-|");
    add(@"|-[m_CopyRight]-[m_CopyLeft]-[m_Sync]-(>=8)-[close]-|");
    add(@"V:|-[left_label]-(4)-[right_label]-[m_Rescan]-(6)-[m_Status]-(6)-[scroll(>=160)]-(6)-[hint]-[m_CopyRight]-|");
    for( NSView *v in @[m_CompareContents, m_ShowIdentical] )
        [content addConstraint:[v.centerYAnchor constraintEqualToAnchor:m_Rescan.centerYAnchor]];
    [content addConstraint:[m_Spinner.centerYAnchor constraintEqualToAnchor:m_Status.centerYAnchor]];
    for( NSView *v in @[m_CopyLeft, m_Sync, close] )
        [content addConstraint:[v.centerYAnchor constraintEqualToAnchor:m_CopyRight.centerYAnchor]];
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
    [self rescan];
}

- (void)windowWillClose:(NSNotification *) [[maybe_unused]] _notification
{
    m_Closed = true;
    if( m_Scan )
        m_Scan->cancelled = true; // stops a scan or a copy preparation
    m_Table.dataSource = nil;
    m_Table.delegate = nil;
    // Copies already confirmed keep running one after another, and the panels refresh through the operations
    // themselves; the controller stays alive until the last one has finished. Otherwise let go of it once the
    // window has finished closing.
    if( !m_Preparing && m_PendingOperations == 0 && m_QueuedJobs.empty() )
        dispatch_to_main_queue([self] { m_KeepAlive = nil; });
}

#pragma mark - Scanning

- (bool)busy
{
    return m_Scanning || m_Preparing || m_PendingOperations != 0 || !m_QueuedJobs.empty();
}

- (void)rescan
{
    if( m_Closed || m_Preparing || m_PendingOperations != 0 || !m_QueuedJobs.empty() )
        return;
    m_ShowScanSummary = false;
    if( m_Scan )
        m_Scan->cancelled = true;
    m_Scan = std::make_shared<ScanState>();
    const auto scan = m_Scan;

    m_Entries.clear();
    m_Visible.clear();
    [m_Table reloadData];
    [m_Spinner startAnimation:self];
    m_Status.stringValue = NSLocalizedString(@"Comparing…", "Compare Folders in Detail: status");
    m_Scanning = true;
    [self updateControls];

    dc::Options options;
    options.compare_contents = m_CompareContents.state == NSControlStateValueOn;
    options.case_insensitive = m_CaseInsensitive;
    options.cancel = [scan] { return scan->cancelled.load(); };
    __weak NCDeepCompareWindowController *weak_self = self;
    // Show which folder is being read, at most a few times per second.
    options.progress = [weak_self, scan](const std::string &_relative_dir) {
        using namespace std::chrono;
        const int64_t now = duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
        if( now - scan->last_progress_ms.load() < 200 )
            return;
        scan->last_progress_ms = now;
        dispatch_to_main_queue([weak_self, scan, dir = _relative_dir] {
            NCDeepCompareWindowController *const me = weak_self;
            if( me && !me->m_Closed && scan == me->m_Scan && me->m_Scanning )
                me->m_Status.stringValue =
                    [NSString stringWithFormat:NSLocalizedString(@"Comparing %@…", "Compare Folders in Detail: status"),
                                               ToNS(dir.empty() ? std::string("/") : dir)];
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
        m_Status.stringValue = [NSString
            stringWithFormat:NSLocalizedString(@"The comparison failed: %@", "Compare Folders in Detail: status"),
                             ToNS(_result.error().LocalizedFailureReason())];
        [self updateControls];
        return;
    }
    m_Entries = std::move(*_result);
    m_ShowScanSummary = true;
    [self refilter];
}

- (void)refilter
{
    const bool show_identical = m_ShowIdentical.state == NSControlStateValueOn;
    m_Visible.clear();
    size_t differences = 0;
    for( size_t i = 0; i < m_Entries.size(); ++i ) {
        const bool identical = m_Entries[i].difference == dc::Difference::Same;
        if( !identical )
            ++differences;
        if( !identical || show_identical )
            m_Visible.push_back(i);
    }
    [m_Table reloadData];
    if( !self.busy && m_ShowScanSummary ) {
        if( differences == 0 )
            m_Status.stringValue = NSLocalizedString(@"No differences", "Compare Folders in Detail: status");
        else if( differences == 1 )
            m_Status.stringValue = NSLocalizedString(@"1 difference", "Compare Folders in Detail: status");
        else
            m_Status.stringValue =
                [NSString stringWithFormat:NSLocalizedString(@"%zu differences", "Compare Folders in Detail: status"),
                                           differences];
    }
    [self updateControls];
}

- (void)updateControls
{
    // Nothing that would change or act on the result while a scan, a copy preparation or copies are running.
    const bool can_copy = !self.busy && !m_Visible.empty();
    m_CopyRight.enabled = can_copy && m_RightWritable;
    m_CopyLeft.enabled = can_copy && m_LeftWritable;
    m_Sync.enabled = can_copy && m_LeftWritable && m_RightWritable;
    const bool copying = m_Preparing || m_PendingOperations != 0 || !m_QueuedJobs.empty();
    m_Rescan.enabled = !copying;
    m_CompareContents.enabled = !copying;
}

#pragma mark - Table

- (NSInteger)numberOfRowsInTableView:(NSTableView *) [[maybe_unused]] _table_view
{
    return static_cast<NSInteger>(m_Visible.size());
}

- (NSString *)describeSide:(const std::optional<dc::Side> &)_side
{
    if( !_side )
        return NSLocalizedString(@"Missing", "Compare Folders in Detail: an item absent on one side");
    switch( _side->kind ) {
        case dc::Kind::Folder:
            return NSLocalizedString(@"Folder", "Compare Folders in Detail: kind of item");
        case dc::Kind::Symlink:
            return [NSString stringWithFormat:@"→ %@", _side->symlink_target ? ToNS(*_side->symlink_target) : @"?"];
        case dc::Kind::Special:
            return NSLocalizedString(@"Special file", "Compare Folders in Detail: kind of item");
        case dc::Kind::RegularFile:
            break;
    }
    NSMutableArray<NSString *> *const parts = [NSMutableArray array];
    if( _side->size )
        [parts addObject:[m_SizeFormatter stringFromByteCount:static_cast<long long>(*_side->size)]];
    if( _side->mtime )
        [parts addObject:[m_DateFormatter
                             stringFromDate:[NSDate dateWithTimeIntervalSince1970:static_cast<double>(*_side->mtime)]]];
    return [parts componentsJoinedByString:@", "];
}

- (NSView *)tableView:(NSTableView *)_table_view viewForTableColumn:(NSTableColumn *)_column row:(NSInteger)_row
{
    if( _row < 0 || static_cast<size_t>(_row) >= m_Visible.size() )
        return nil;
    const dc::Entry &entry = m_Entries[m_Visible[static_cast<size_t>(_row)]];
    NCDeepCompareCellView *cell = [_table_view makeViewWithIdentifier:_column.identifier owner:self];
    if( !cell ) {
        cell = [[NCDeepCompareCellView alloc] init];
        cell.identifier = _column.identifier;
        NSTextField *const text = [NSTextField labelWithString:@""];
        text.translatesAutoresizingMaskIntoConstraints = false;
        text.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [cell addSubview:text];
        cell.textField = text;
        [NSLayoutConstraint activateConstraints:@[
            [text.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:2],
            [text.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-2],
            [text.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];
    }
    NSString *const identifier = _column.identifier;
    NSString *value = @"";
    NSColor *color = NSColor.labelColor;
    cell.textField.toolTip = nil;
    if( [identifier isEqualToString:@"status"] ) {
        value = DescribeDifference(entry.difference);
        color = ColorForDifference(entry.difference);
        if( !entry.error.empty() )
            cell.textField.toolTip = ToNS(entry.error);
    }
    else if( [identifier isEqualToString:@"path"] )
        value = ToNS(entry.path);
    else if( [identifier isEqualToString:@"left"] )
        value = [self describeSide:entry.left];
    else
        value = [self describeSide:entry.right];
    cell.textField.stringValue = value ?: @"";
    cell.normalColor = color;
    cell.textField.textColor =
        cell.backgroundStyle == NSBackgroundStyleEmphasized ? NSColor.alternateSelectedControlTextColor : color;
    return cell;
}

#pragma mark - Actions

- (void)onRescan:(id) [[maybe_unused]] _sender
{
    [self rescan];
}

- (void)onShowIdentical:(id) [[maybe_unused]] _sender
{
    [self refilter];
}

- (void)onClose:(id) [[maybe_unused]] _sender
{
    [self.window performClose:self];
}

// The rows the copy buttons act on: the selected ones, or all listed ones.
- (std::vector<const dc::Entry *>)targetEntries
{
    std::vector<const dc::Entry *> entries;
    NSIndexSet *const selected = m_Table.selectedRowIndexes;
    if( selected.count != 0 ) {
        for( NSUInteger index = selected.firstIndex; index != NSNotFound;
             index = [selected indexGreaterThanIndex:index] )
            if( index < m_Visible.size() )
                entries.push_back(&m_Entries[m_Visible[index]]);
    }
    else {
        for( const size_t i : m_Visible )
            entries.push_back(&m_Entries[i]);
    }
    return entries;
}

- (void)onCopyToRight:(id) [[maybe_unused]] _sender
{
    std::vector<PlannedCopy> plan;
    size_t skipped = 0;
    for( const dc::Entry *e : [self targetEntries] )
        if( dc::CopiesToRight(e->difference) ) {
            if( CanCopy(*e, Direction::ToRight) )
                plan.push_back(Plan(*e, Direction::ToRight));
            else
                ++skipped;
        }
    [self confirmAndCopy:std::move(plan) skipped:skipped];
}

- (void)onCopyToLeft:(id) [[maybe_unused]] _sender
{
    std::vector<PlannedCopy> plan;
    size_t skipped = 0;
    for( const dc::Entry *e : [self targetEntries] )
        if( dc::CopiesToLeft(e->difference) ) {
            if( CanCopy(*e, Direction::ToLeft) )
                plan.push_back(Plan(*e, Direction::ToLeft));
            else
                ++skipped;
        }
    [self confirmAndCopy:std::move(plan) skipped:skipped];
}

- (void)onSyncBothWays:(id) [[maybe_unused]] _sender
{
    std::vector<PlannedCopy> plan;
    size_t skipped = 0;
    for( const dc::Entry *e : [self targetEntries] ) {
        const dc::SyncDirection sync = dc::SyncBothWays(e->difference);
        if( sync == dc::SyncDirection::None )
            continue;
        const Direction direction = sync == dc::SyncDirection::ToRight ? Direction::ToRight : Direction::ToLeft;
        if( CanCopy(*e, direction) )
            plan.push_back(Plan(*e, direction));
        else
            ++skipped;
    }
    [self confirmAndCopy:std::move(plan) skipped:skipped];
}

- (void)showMessage:(NSString *)_message details:(NSString *)_details
{
    Alert *const alert = [[Alert alloc] init];
    alert.messageText = _message;
    alert.informativeText = _details;
    [alert addButtonWithTitle:NSLocalizedString(@"OK", "")];
    [alert beginSheetModalForWindow:self.window
                  completionHandler:^([[maybe_unused]] NSModalResponse _response){
                  }];
}

- (void)confirmAndCopy:(std::vector<PlannedCopy>)_plan skipped:(size_t)_skipped
{
    if( m_Closed || self.busy )
        return;
    if( _plan.empty() ) {
        [self
            showMessage:NSLocalizedString(@"Nothing to copy", "Compare Folders in Detail: alert")
                details:
                    NSLocalizedString(
                        @"None of these rows can be copied in this direction. Items that are newer on the other side, "
                        @"items of different kinds, name clashes, unreadable items, special files "
                        @"and pairs whose names differ only in case or Unicode form are never copied.",
                        "Compare Folders in Detail: alert")];
        return;
    }
    size_t to_right = 0;
    for( const auto &item : _plan )
        if( item.direction == Direction::ToRight )
            ++to_right;
    const size_t to_left = _plan.size() - to_right;

    Alert *const alert = [[Alert alloc] init];
    alert.messageText =
        _plan.size() == 1
            ? NSLocalizedString(@"Copy 1 item?", "Compare Folders in Detail: alert")
            : [NSString stringWithFormat:NSLocalizedString(@"Copy %zu items?", "Compare Folders in Detail: alert"),
                                         _plan.size()];
    alert.informativeText = [NSString
        stringWithFormat:NSLocalizedString(
                             @"%zu to the right, %zu to the left. Items missing on the other side are "
                             @"copied unless something with that name appeared meanwhile; newer files "
                             @"replace older ones only; for files of the same date and changed links you'll be asked.",
                             "Compare Folders in Detail: alert"),
                         to_right,
                         to_left];
    if( _skipped != 0 ) {
        NSString *const note =
            _skipped == 1
                ? NSLocalizedString(@"1 item will be left alone: a special file, or a pair whose names differ only in "
                                    @"case or Unicode form.",
                                    "Compare Folders in Detail: alert")
                : [NSString stringWithFormat:NSLocalizedString(@"%zu items will be left alone: special files, or pairs "
                                                               @"whose names differ only in case or Unicode form.",
                                                               "Compare Folders in Detail: alert"),
                                             _skipped];
        alert.informativeText = [alert.informativeText stringByAppendingFormat:@"\n\n%@", note];
    }
    [alert addButtonWithTitle:NSLocalizedString(@"Copy", "Compare Folders in Detail: alert button")];
    [alert addButtonWithTitle:NSLocalizedString(@"Cancel", "")];
    __weak NCDeepCompareWindowController *weak_self = self;
    auto plan = std::make_shared<std::vector<PlannedCopy>>(std::move(_plan));
    [alert beginSheetModalForWindow:self.window
                  completionHandler:^(NSModalResponse _response) {
                    if( _response == NSAlertFirstButtonReturn )
                        if( NCDeepCompareWindowController *const me = weak_self; me && !me->m_Closed )
                            [me prepareCopying:plan];
                  }];
}

- (void)prepareCopying:(std::shared_ptr<std::vector<PlannedCopy>>)_plan
{
    if( m_Closed || self.busy )
        return;
    m_Preparing = true;
    m_ShowScanSummary = false;
    [m_Spinner startAnimation:self];
    m_Status.stringValue = NSLocalizedString(@"Preparing to copy…", "Compare Folders in Detail: status");
    [self updateControls];

    __weak NCDeepCompareWindowController *weak_self = self;
    const auto scan = m_Scan;
    dispatch_to_background([weak_self,
                            scan,
                            plan = std::move(_plan),
                            case_insensitive = m_CaseInsensitive,
                            left_host = m_LeftHost,
                            left_path = m_LeftPath,
                            right_host = m_RightHost,
                            right_path = m_RightPath] {
        // Group by direction, policy, source folder and destination folder; read each source folder once.
        using Key = std::tuple<Direction, dc::ExistingItemPolicy, std::string, std::string>;
        std::map<Key, std::vector<const PlannedCopy *>> groups;
        for( const PlannedCopy &p : *plan )
            groups[{p.direction, p.policy, p.source_dir, p.destination_dir}].push_back(&p);

        std::vector<CopyJob> jobs;
        std::vector<std::string> changed; // items that are gone, changed, or appeared where only a copy should go
        // Fresh listings of the folders involved, by side and relative folder; null if a folder couldn't be read.
        std::map<std::pair<bool, std::string>, std::shared_ptr<const dc::FolderSnapshot>> snapshots;
        const VFSCancelChecker cancel = [scan] { return scan && scan->cancelled.load(); };
        const auto fetch = [&](bool _left, const std::string &_relative_dir) {
            const auto [it, inserted] = snapshots.try_emplace({_left, _relative_dir});
            if( inserted ) {
                const VFSHostPtr &host = _left ? left_host : right_host;
                const auto &base = _left ? left_path : right_path;
                const auto path = AbsoluteDir(base, _relative_dir);
                // Read afresh: FTP and WebDAV would otherwise answer from the listings cached by the scan, and the
                // copy decides about existing items by what the host reports.
                const auto &identity = _left ? scan->left_root : scan->right_root;
                if( dc::CopyDirectoryIsSafe(*host, AbsoluteDir(base, {}), identity, path, cancel) )
                    it->second = FetchSnapshot(host, path, case_insensitive, cancel);
            }
            return it->second;
        };
        for( const auto &[key, items] : groups ) {
            // Nothing will be copied once something changed, so stop reading.
            if( cancel() || !changed.empty() )
                break;
            const auto &[direction, policy, source_dir, destination_dir] = key;
            const bool to_right = direction == Direction::ToRight;
            const auto source_folder = fetch(to_right, source_dir);
            const auto destination_folder = fetch(!to_right, destination_dir);
            if( !source_folder || !destination_folder ) {
                const std::string &dir = !source_folder ? source_dir : destination_dir;
                changed.push_back(dir.empty() ? std::string("/") : dir);
                break;
            }
            CopyJob job{.plan = {},
                        .items = {},
                        .source = AbsoluteDir(to_right ? left_path : right_path, source_dir),
                        .source_root = AbsoluteDir(to_right ? left_path : right_path, {}),
                        .source_identity = to_right ? scan->left_root : scan->right_root,
                        .source_host = to_right ? left_host : right_host,
                        .destination = AbsoluteDir(to_right ? right_path : left_path, destination_dir),
                        .destination_root = AbsoluteDir(to_right ? right_path : left_path, {}),
                        .destination_identity = to_right ? scan->right_root : scan->left_root,
                        .destination_host = to_right ? right_host : left_host,
                        .policy = policy};
            job.plan.reserve(items.size());
            for( const PlannedCopy *p : items )
                job.plan.push_back(*p);
            auto checked = CheckCopyJob(job, *source_folder, *destination_folder);
            if( !checked ) {
                changed.push_back(std::move(checked.error()));
                break;
            }
            job.items = std::move(*checked);
            jobs.push_back(std::move(job));
        }
        dispatch_to_main_queue([weak_self, jobs = std::move(jobs), changed = std::move(changed)] {
            if( NCDeepCompareWindowController *const me = weak_self )
                [me runJobs:jobs changed:changed];
        });
    });
}

- (void)runJobs:(const std::vector<CopyJob> &)_jobs changed:(const std::vector<std::string> &)_changed
{
    m_Preparing = false;
    [m_Spinner stopAnimation:self];
    if( m_Closed ) {
        m_KeepAlive = nil;
        return;
    }
    if( m_Scan && m_Scan->cancelled ) {
        [self updateControls];
        m_Status.stringValue = NSLocalizedString(@"Nothing was copied", "Compare Folders in Detail: status");
        return;
    }
    if( !_changed.empty() ) {
        // Copy nothing rather than a part: the folders changed since the comparison.
        [self updateControls];
        m_Status.stringValue = NSLocalizedString(@"Nothing was copied", "Compare Folders in Detail: status");
        [self showMessage:NSLocalizedString(@"The folders changed since the comparison",
                                            "Compare Folders in Detail: alert")
                  details:[NSString stringWithFormat:NSLocalizedString(@"Nothing was copied. Rescan and try again. "
                                                                       @"First changed item: %@",
                                                                       "Compare Folders in Detail: alert"),
                                                     ToNS(_changed.front())]];
        return;
    }
    m_QueuedJobs.assign(_jobs.begin(), _jobs.end());
    if( [self startNextJob:true] ) {
        m_Status.stringValue = NSLocalizedString(@"Copying…", "Compare Folders in Detail: status");
        [m_Spinner startAnimation:self];
    }
    else {
        m_Status.stringValue = NSLocalizedString(@"Nothing was copied", "Compare Folders in Detail: status");
        [self showMessage:NSLocalizedString(@"The copy could not be started", "Compare Folders in Detail: alert")
                  details:NSLocalizedString(@"The main window of these panels is no longer available.",
                                            "Compare Folders in Detail: alert")];
    }
    [self updateControls];
}

// Starts the next queued copy. Returns false, dropping the queue, if there was none or it couldn't be started.
- (bool)startNextJob:(bool)_first
{
    if( m_QueuedJobs.empty() )
        return false;
    CopyJob job = std::move(m_QueuedJobs.front());
    m_QueuedJobs.pop_front();
    if( !self.enqueueOperation ) {
        m_QueuedJobs.clear();
        return false;
    }
    auto opts = panel::MakeDefaultFileCopyOptions();
    opts.exist_behavior = ToExistBehavior(job.policy);
    const auto op = std::make_shared<ops::Copying>(std::move(job.items), job.destination, job.destination_host, opts);
    const auto changed = std::make_shared<std::string>();
    op->SetPreflight(
        [job = std::move(job), changed, case_insensitive = m_CaseInsensitive](const VFSCancelChecker &_cancel) {
            const auto snapshot = [&](const VFSHostPtr &_host,
                                      const std::string &_root,
                                      const std::optional<dc::CopyRootIdentity> &_identity,
                                      const std::string &_path) {
                if( !dc::CopyDirectoryIsSafe(*_host, _root, _identity, _path, _cancel) )
                    return std::shared_ptr<const dc::FolderSnapshot>{};
                return FetchSnapshot(_host, _path, case_insensitive, _cancel);
            };
            const auto source = snapshot(job.source_host, job.source_root, job.source_identity, job.source);
            const auto destination =
                source ? snapshot(job.destination_host, job.destination_root, job.destination_identity, job.destination)
                       : nullptr;
            if( _cancel() )
                return false;
            auto checked = source && destination ? CheckCopyJob(job, *source, *destination)
                                                 : std::unexpected(!source ? job.source : job.destination);
            if( !checked )
                *changed = std::move(checked.error());
            return checked.has_value();
        });
    __weak NCDeepCompareWindowController *weak_self = self;
    // An operation may report its end more than once, e.g. when it is stopped after it has completed; only the
    // first report counts. Touched on the main queue only.
    const auto reported = std::make_shared<bool>(false);
    const auto observe = [&](uint64_t _what, bool _stopped) {
        op->ObserveUnticketed(_what, [weak_self, _stopped, reported, changed] {
            dispatch_to_main_queue([weak_self, _stopped, reported, changed] {
                if( *reported )
                    return;
                *reported = true;
                if( NCDeepCompareWindowController *const me = weak_self )
                    [me operationFinished:_stopped changed:*changed];
            });
        });
    };
    observe(ops::Operation::NotifyAboutCompletion, false);
    observe(ops::Operation::NotifyAboutStop, true);
    if( !self.enqueueOperation(op, _first) ) {
        m_QueuedJobs.clear();
        return false;
    }
    ++m_PendingOperations;
    return true;
}

- (void)operationFinished:(bool)_stopped changed:(const std::string &)_changed
{
    if( m_PendingOperations > 0 )
        --m_PendingOperations;
    if( m_PendingOperations > 0 )
        return;
    if( _stopped ) {
        // The user stopped a copy: don't start the rest, and leave the list as it is until a rescan.
        m_QueuedJobs.clear();
        [m_Spinner stopAnimation:self];
        if( m_Closed ) {
            m_KeepAlive = nil;
            return;
        }
        m_Status.stringValue = NSLocalizedString(@"Copying was stopped. Rescan to see the current state.",
                                                 "Compare Folders in Detail: status");
        if( !_changed.empty() )
            [self
                showMessage:NSLocalizedString(@"The folders changed before copying", "Compare Folders in Detail: alert")
                    details:[NSString stringWithFormat:NSLocalizedString(@"First changed item: %@",
                                                                         "Compare Folders in Detail: alert"),
                                                       ToNS(_changed)]];
        [self updateControls];
        return;
    }
    const bool had_more = !m_QueuedJobs.empty();
    if( [self startNextJob:false] )
        return;
    [m_Spinner stopAnimation:self];
    if( m_Closed ) {
        m_KeepAlive = nil; // the last copy confirmed before the window was closed has finished
        return;
    }
    if( had_more )
        [self showMessage:NSLocalizedString(@"The remaining copies could not be started",
                                            "Compare Folders in Detail: alert")
                  details:NSLocalizedString(@"The main window of these panels is no longer available.",
                                            "Compare Folders in Detail: alert")];
    [self rescan];
}

@end
