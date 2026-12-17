// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "FindFilesSheetController.h"
#include <Base/DispatchGroup.h>
#include <Base/dispatch_cpp.h>
#include <Config/RapidJSON.h>
#include <NimbleCommander/Bootstrap/Config.h>
#include <NimbleCommander/Core/VFSInstanceManager.h>
#include <NimbleCommander/Core/VFSInstancePromise.h>
#include <NimbleCommander/States/FilePanels/PanelAux.h>
#include <NimbleCommander/States/FilePanels/PanelView.h>
#include <Panel/FindFilesData.h>
#include <Utility/ByteCountFormatter.h>
#include <Utility/Encodings.h>
#include <Utility/NSTimer+Tolerance.h>
#include <Utility/ObjCpp.h>
#include <Utility/PathManip.h>
#include <Utility/SheetWithHotkeys.h>
#include <Utility/StringExtras.h>
#include <VFS/SearchForFiles.h>
#include <NimbleCommander/Core/ParallelContentSearch.h>
#include <NimbleCommander/Core/ParallelFileSearch.h>
#include <algorithm>
#include <atomic>
#include <cstdio>
#include <fmt/format.h>
#include <iostream>

static const auto g_StateMaskHistory = "filePanel.findFilesSheet.maskHistory";
static const auto g_StateTextHistory = "filePanel.findFilesSheet.textHistory";
static const int g_MaximumSearchResults = 262144;

static constexpr size_t g_MaximumMaskHistoryElements = 16;

using namespace nc::panel;
using nc::vfs::SearchForFiles;

static std::string ensure_tr_slash(std::string _str)
{
    if( _str.empty() || _str.back() != '/' )
        _str += '/';
    return _str;
}

static std::string ensure_no_tr_slash(std::string _str)
{
    if( _str.empty() || _str == "/" )
        return _str;

    if( _str.back() == '/' )
        _str.pop_back();

    return _str;
}

static std::string to_relative_path(const VFSHostPtr &_in_host, std::string _path, const std::string &_base_path)
{
    VFSHostPtr a = _in_host;
    while( a ) {
        _path.insert(0, a->JunctionPath());
        a = a->Parent();
    }

    if( _base_path.length() > 1 && _path.starts_with(_base_path) )
        _path.replace(0, _base_path.length(), "./");
    return _path;
}

class FindFilesSheetComboHistory : public std::vector<std::string>
{
public:
    FindFilesSheetComboHistory(int _max, const char *_config_path) : m_Max(_max), m_Path(_config_path)
    {
        auto arr = StateConfig().Get(m_Path);
        if( arr.GetType() == rapidjson::kArrayType )
            for( auto i = arr.Begin(), e = arr.End(); i != e; ++i )
                if( i->GetType() == rapidjson::kStringType )
                    emplace_back(i->GetString());
    }

    ~FindFilesSheetComboHistory()
    {
        nc::config::Value arr(rapidjson::kArrayType);
        for( const auto &s : *this )
            arr.PushBack(nc::config::Value(s.c_str(), nc::config::g_CrtAllocator), nc::config::g_CrtAllocator);
        StateConfig().Set(m_Path, arr);
    }

    void insert_unique(const std::string &_value)
    {
        std::erase_if(*this, [&](auto &_s) { return _s == _value; });
        insert(begin(), _value);
        while( size() > static_cast<size_t>(m_Max) )
            pop_back();
    }

private:
    const int m_Max;
    const char *m_Path;
};

@interface FindFilesSheetFoundItem : NSObject
@property(nonatomic, readonly) const FindFilesSheetControllerFoundItem &data;
@property(nonatomic, readonly) NSString *location;
@property(nonatomic, readonly) NSString *filename;
@property(nonatomic, readonly) uint64_t size;
@property(nonatomic, readonly) uint64_t mdate;
@end

@implementation FindFilesSheetFoundItem {
    FindFilesSheetControllerFoundItem m_Data;
    NSString *m_Location;
    NSString *m_Filename;
}

- (id)initWithFoundItem:(FindFilesSheetControllerFoundItem &&)_item
{
    self = [super init];
    if( self ) {
        m_Data = std::move(_item);
    }
    return self;
}

- (NSString *)location
{
    if( m_Location == nil )
        m_Location = [NSString stringWithUTF8StdString:m_Data.rel_path];
    return m_Location;
}

- (NSString *)filename
{
    if( m_Filename == nil )
        m_Filename = [NSString stringWithUTF8StdString:m_Data.filename];
    return m_Filename;
}

- (uint64_t)size
{
    return m_Data.st.mode_bits.dir ? std::numeric_limits<uint64_t>::max() : m_Data.st.size;
}

- (uint64_t)mdate
{
    return m_Data.st.mtime.tv_sec;
}

- (const FindFilesSheetControllerFoundItem &)data
{
    return m_Data;
}

@end

@interface FindFilesSheetSizeToStringTransformer : NSValueTransformer
@end
@implementation FindFilesSheetSizeToStringTransformer
+ (Class)transformedValueClass
{
    return NSString.class;
}
- (id)transformedValue:(id)_value
{
    if( _value == nil )
        return nil;

    const uint64_t val = [_value unsignedLongLongValue];
    if( val == std::numeric_limits<uint64_t>::max() ) {
        return NSLocalizedString(@"__MODERNPRESENTATION_FOLDER_WORD",
                                 "Folders dummy string when size is not available, for English is 'Folder'");
    }
    else {
        const auto &bf = ByteCountFormatter::Instance();
        return bf.ToNSString(val, ByteCountFormatter::Fixed6);
    }
}
@end

@interface FindFilesSheetTimeToStringTransformer : NSValueTransformer
@end
@implementation FindFilesSheetTimeToStringTransformer
+ (Class)transformedValueClass
{
    return NSString.class;
}
- (id)transformedValue:(id)value
{
    static NSDateFormatter *formatter;
    static std::once_flag once;
    std::call_once(once, [] {
        formatter = [NSDateFormatter new];
        formatter.locale = NSLocale.currentLocale;
        formatter.dateStyle = NSDateFormatterShortStyle;
    });

    if( value == nil )
        return nil;
    NSDate *date = [NSDate dateWithTimeIntervalSince1970:static_cast<double>([value unsignedLongLongValue])];
    return [formatter stringFromDate:date];
}
@end

@interface FindFilesSheetController ()

@property(nonatomic) bool didAnySearchStarted;
@property(nonatomic) bool searchingNow;

@property(nonatomic) NSButton *CloseButton;
@property(nonatomic) NSButton *SearchButton;
@property(nonatomic) NSButton *GoToButton;
@property(nonatomic) NSButton *ViewButton;
@property(nonatomic) NSButton *PanelButton;
@property(nonatomic) NSSearchField *maskSearchField;
@property(nonatomic) NSSearchField *textSearchField;
@property(nonatomic) NSTextField *LookingIn;
@property(nonatomic) NSTableView *TableView;
@property(nonatomic) NSArrayController *ArrayController;
@property(nonatomic) NSPopUpButton *SizeRelationPopUp;
@property(nonatomic) NSTextField *SizeTextField;
@property(nonatomic) NSString *SizeTextFieldValue;
@property(nonatomic) NSPopUpButton *SizeMetricPopUp;
@property(nonatomic) NSButton *SearchInSubDirsButton;
@property(nonatomic) NSButton *SearchInArchivesButton;
@property(nonatomic) NSPopUpButton *searchForPopup;
@property(nonatomic) NSTextField *itemsFoundLabel;
@property(nonatomic) NSTextField *itemsFoundCountLabel;
@property(nonatomic) NSProgressIndicator *progressIndicator;
@property(nonatomic) NSTextField *invalidMaskWarningLabel;
@property(nonatomic) NSMutableArray *FoundItems;
@property(nonatomic) FindFilesSheetFoundItem *focusedItem; // may be nullptr
@property(nonatomic) bool focusedItemIsReg;
@property(nonatomic) bool filenameMaskIsOk;

@end

@implementation FindFilesSheetController {
    std::shared_ptr<VFSHost> m_Host;
    std::string m_Path;
    std::unique_ptr<SearchForFiles> m_FileSearch;
    // The native fast path: a parallel walk that bypasses the VFS abstraction. Only used when the
    // host, the filters and the search options allow it - otherwise m_FileSearch does the work.
    std::unique_ptr<nc::core::ParallelFileSearch> m_ParallelFileSearch;
    std::unique_ptr<nc::core::ParallelContentSearch> m_ParallelContentSearch;
    std::mutex m_EngineMutex;
    std::atomic_uint64_t m_SearchGeneration;
    NSDateFormatter *m_DateFormatter;

    bool m_UIChanged;
    bool m_DidAnySearchStarted;
    bool m_SearchingNow;
    bool m_FocusedItemIsReg;
    bool m_FilenameMaskIsOk;
    FindFilesSheetFoundItem *m_FocusedItem;
    NSMutableArray *m_FoundItems; // is controlled by ArrayController
    FindFilesSheetSizeToStringTransformer *m_SizeTransformer;
    FindFilesSheetTimeToStringTransformer *m_TimeTransformer;

    bool m_RegexSearch;
    bool m_CaseSensitiveTextSearch;
    bool m_WholePhraseTextSearch;
    bool m_NotContainingTextSearch;
    nc::utility::Encoding m_TextSearchEncoding;

    std::vector<nc::panel::FindFilesMask> m_MaskHistory;
    std::unique_ptr<FindFilesSheetComboHistory> m_TextHistory;

    NSMutableArray *m_FoundItemsBatch;
    std::atomic<size_t> m_QueuedResultsCount;
    NSTimer *m_BatchDrainTimer;
    nc::base::SerialQueue m_BatchQueue;
    nc::base::DispatchGroup m_StatGroup; // for native VFS
    nc::base::SerialQueue m_StatQueue;   // for custom VFS

    std::string m_LookingInPath;
    std::mutex m_LookingInPathGuard;
    NSTimer *m_LookingInPathUpdateTimer;

    FindFilesSheetFoundItem *m_DoubleClickedItem;
    std::function<void(const std::vector<nc::vfs::VFSPath> &_filepaths)> m_OnPanelize;
    std::function<void(const nc::panel::FindFilesSheetViewRequest &)> m_OnView;
}

@synthesize FoundItems = m_FoundItems;
@synthesize host = m_Host;
@synthesize path = m_Path;
@synthesize onPanelize = m_OnPanelize;
@synthesize onView = m_OnView;
@synthesize vfsInstanceManager;
@synthesize didAnySearchStarted = m_DidAnySearchStarted;
@synthesize searchingNow = m_SearchingNow;
@synthesize CloseButton;
@synthesize SearchButton;
@synthesize GoToButton;
@synthesize ViewButton;
@synthesize PanelButton;
@synthesize maskSearchField;
@synthesize textSearchField;
@synthesize LookingIn;
@synthesize TableView;
@synthesize ArrayController;
@synthesize SizeRelationPopUp;
@synthesize SizeTextField;
@synthesize SizeTextFieldValue;
@synthesize SizeMetricPopUp;
@synthesize SearchInSubDirsButton;
@synthesize SearchInArchivesButton;
@synthesize searchForPopup;
@synthesize itemsFoundLabel;
@synthesize itemsFoundCountLabel;
@synthesize progressIndicator;
@synthesize invalidMaskWarningLabel;
@synthesize focusedItem = m_FocusedItem;
@synthesize focusedItemIsReg = m_FocusedItemIsReg;
@synthesize filenameMaskIsOk = m_FilenameMaskIsOk;

- (instancetype)init
{
    self = [super init];
    if( self ) {
        m_FileSearch = std::make_unique<SearchForFiles>();
        m_FoundItems = [[NSMutableArray alloc] initWithCapacity:4096];
        m_FoundItemsBatch = [[NSMutableArray alloc] initWithCapacity:4096];
        m_SizeTransformer = [[FindFilesSheetSizeToStringTransformer alloc] init];
        m_TimeTransformer = [[FindFilesSheetTimeToStringTransformer alloc] init];
        m_QueuedResultsCount.store(0, std::memory_order_relaxed);
        m_RegexSearch = false;
        m_CaseSensitiveTextSearch = false;
        m_WholePhraseTextSearch = false;
        m_NotContainingTextSearch = false;
        m_TextSearchEncoding = nc::utility::Encoding::ENCODING_UTF8;
        m_MaskHistory = nc::panel::LoadFindFilesMasks(StateConfig(), g_StateMaskHistory);
        m_TextHistory = std::make_unique<FindFilesSheetComboHistory>(16, g_StateTextHistory);
        m_UIChanged = true;
        m_FocusedItem = nil;
        m_FocusedItemIsReg = false;
        m_DidAnySearchStarted = false;
        m_SearchingNow = false;
        m_FilenameMaskIsOk = true;
    }
    return self;
}

- (void)setDidAnySearchStarted:(bool)_started
{
    m_DidAnySearchStarted = _started;
    if( self.isWindowLoaded )
        [self syncUIState];
}

- (void)setSearchingNow:(bool)_searching
{
    m_SearchingNow = _searching;
    if( self.isWindowLoaded )
        [self syncUIState];
}

- (void)setFocusedItem:(FindFilesSheetFoundItem *)_item
{
    m_FocusedItem = _item;
    if( self.isWindowLoaded )
        [self syncUIState];
}

- (void)setFocusedItemIsReg:(bool)_is_reg
{
    m_FocusedItemIsReg = _is_reg;
    if( self.isWindowLoaded )
        [self syncUIState];
}

- (void)setFilenameMaskIsOk:(bool)_ok
{
    m_FilenameMaskIsOk = _ok;
    if( self.isWindowLoaded )
        [self syncUIState];
}

- (void)syncUIState
{
    const bool searching = m_SearchingNow;
    const NSUInteger count = [self.ArrayController.arrangedObjects count];

    self.SearchButton.title = searching ? NSLocalizedString(@"Stop", "Find files stop button title")
                                        : NSLocalizedString(@"Search", "Find files search button title");
    if( searching )
        [self.progressIndicator startAnimation:nil];
    else
        [self.progressIndicator stopAnimation:nil];

    self.itemsFoundLabel.hidden = !m_DidAnySearchStarted;
    self.itemsFoundCountLabel.hidden = !m_DidAnySearchStarted;
    self.itemsFoundCountLabel.stringValue = [NSString stringWithFormat:@"%lu", static_cast<unsigned long>(count)];

    self.ViewButton.enabled = (m_FocusedItem != nil) && m_FocusedItemIsReg;
    self.GoToButton.enabled = (m_FocusedItem != nil);
    self.PanelButton.enabled = (count > 0) && !searching;
    self.invalidMaskWarningLabel.hidden = m_FilenameMaskIsOk;

    self.SearchInSubDirsButton.enabled = !searching;
    self.SearchInArchivesButton.enabled = !searching;
    self.searchForPopup.enabled = !searching;
    self.maskSearchField.enabled = !searching;
    self.textSearchField.enabled = !searching;
    self.SizeRelationPopUp.enabled = !searching;
    self.SizeTextField.enabled = !searching;
    self.SizeMetricPopUp.enabled = !searching;
}

- (void)loadWindow
{
    const auto style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
                       NSWindowStyleMaskResizable;
    NCSheetWithHotkeys *const win = [[NCSheetWithHotkeys alloc] initWithContentRect:NSMakeRect(0., 0., 622., 696.)
                                                                          styleMask:style
                                                                            backing:NSBackingStoreBuffered
                                                                              defer:true];
    win.minSize = NSMakeSize(480., 400.);
    win.releasedWhenClosed = false;
    win.allowsToolTipsWhenApplicationIsInactive = false;
    win.autorecalculatesKeyViewLoop = false;
    win.frameAutosaveName = @"FindFilesSheet";

    NSView *const content = win.contentView;

    NSArrayController *const ac = [[NSArrayController alloc] init];
    ac.objectClass = FindFilesSheetFoundItem.class;
    ac.editable = false;
    ac.selectsInsertedObjects = false;
    ac.avoidsEmptySelection = false;
    ac.automaticallyRearrangesObjects = true;
    ac.content = m_FoundItems;
    self.ArrayController = ac;

    auto make_right_label = ^(NSString *title) {
      NSTextField *const tf = [NSTextField labelWithString:title];
      tf.translatesAutoresizingMaskIntoConstraints = false;
      tf.alignment = NSTextAlignmentRight;
      [tf setContentHuggingPriority:NSLayoutPriorityDefaultLow + 1.
                     forOrientation:NSLayoutConstraintOrientationHorizontal];
      [content addSubview:tf];
      return tf;
    };

    NSTextField *const mask_lbl =
        make_right_label(NSLocalizedString(@"Search for items using mask:", "Find files mask field label"));

    NSSearchField *const mask_sf = [[NSSearchField alloc] initWithFrame:NSZeroRect];
    mask_sf.translatesAutoresizingMaskIntoConstraints = false;
    mask_sf.focusRingType = NSFocusRingTypeNone;
    mask_sf.toolTip = @"^M";
    mask_sf.usesSingleLineMode = true;
    mask_sf.sendsWholeSearchString = true;
    mask_sf.continuous = true;
    mask_sf.delegate = self;
    [content addSubview:mask_sf];
    self.maskSearchField = mask_sf;

    NSTextField *const warn_lbl = [NSTextField labelWithString:@"\u26A0\uFE0F"];
    warn_lbl.translatesAutoresizingMaskIntoConstraints = false;
    warn_lbl.toolTip = NSLocalizedString(@"The filename mask is invalid", "Find files invalid mask warning tooltip");
    warn_lbl.hidden = true;
    [content addSubview:warn_lbl];
    self.invalidMaskWarningLabel = warn_lbl;

    NSButton *const subdirs_cb = [NSButton checkboxWithTitle:NSLocalizedString(@"Look in subdirectories", "")
                                                      target:self
                                                      action:@selector(onSearchSettingsUIChanged:)];
    subdirs_cb.translatesAutoresizingMaskIntoConstraints = false;
    subdirs_cb.controlSize = NSControlSizeSmall;
    subdirs_cb.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    subdirs_cb.state = NSControlStateValueOn;
    [content addSubview:subdirs_cb];
    self.SearchInSubDirsButton = subdirs_cb;

    NSButton *const archives_cb = [NSButton checkboxWithTitle:NSLocalizedString(@"Look in archives", "")
                                                       target:self
                                                       action:@selector(onSearchSettingsUIChanged:)];
    archives_cb.translatesAutoresizingMaskIntoConstraints = false;
    archives_cb.controlSize = NSControlSizeSmall;
    archives_cb.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    archives_cb.state = NSControlStateValueOff;
    [content addSubview:archives_cb];
    self.SearchInArchivesButton = archives_cb;

    NSTextField *const search_for_lbl = [NSTextField labelWithString:NSLocalizedString(@"Search for:", "")];
    search_for_lbl.translatesAutoresizingMaskIntoConstraints = false;
    search_for_lbl.controlSize = NSControlSizeSmall;
    search_for_lbl.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    [content addSubview:search_for_lbl];

    NSPopUpButton *const search_for_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:false];
    search_for_popup.translatesAutoresizingMaskIntoConstraints = false;
    search_for_popup.controlSize = NSControlSizeSmall;
    search_for_popup.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    search_for_popup.target = self;
    search_for_popup.action = @selector(onSearchSettingsUIChanged:);
    auto add_menu_item = ^(NSPopUpButton *popup, NSString *title, NSInteger tag) {
      NSMenuItem *const it = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
      it.tag = tag;
      [popup.menu addItem:it];
    };
    add_menu_item(search_for_popup, NSLocalizedString(@"Files and folders", ""), 0);
    add_menu_item(search_for_popup, NSLocalizedString(@"Files", ""), 1);
    add_menu_item(search_for_popup, NSLocalizedString(@"Folders", ""), 2);
    [content addSubview:search_for_popup];
    self.searchForPopup = search_for_popup;

    NSTextField *const text_lbl = make_right_label(NSLocalizedString(@"Containing text:", ""));

    NSSearchField *const text_sf = [[NSSearchField alloc] initWithFrame:NSZeroRect];
    text_sf.translatesAutoresizingMaskIntoConstraints = false;
    text_sf.focusRingType = NSFocusRingTypeNone;
    text_sf.toolTip = @"^T";
    text_sf.usesSingleLineMode = true;
    text_sf.sendsWholeSearchString = true;
    text_sf.continuous = true;
    text_sf.delegate = self;
    [content addSubview:text_sf];
    self.textSearchField = text_sf;

    NSTextField *const size_lbl = make_right_label(NSLocalizedString(@"With size:", ""));

    NSPopUpButton *const size_rel = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:false];
    size_rel.translatesAutoresizingMaskIntoConstraints = false;
    size_rel.target = self;
    size_rel.action = @selector(onSearchSettingsUIChanged:);
    add_menu_item(size_rel, @"\u2265", 0);
    add_menu_item(size_rel, @"=", 1);
    add_menu_item(size_rel, @"\u2264", 2);
    [content addSubview:size_rel];
    self.SizeRelationPopUp = size_rel;

    NSTextField *const size_tf = [[NSTextField alloc] initWithFrame:NSZeroRect];
    size_tf.translatesAutoresizingMaskIntoConstraints = false;
    size_tf.focusRingType = NSFocusRingTypeNone;
    size_tf.toolTip = @"^S";
    size_tf.alignment = NSTextAlignmentRight;
    size_tf.placeholderString = @"0";
    size_tf.usesSingleLineMode = true;
    size_tf.continuous = true;
    size_tf.delegate = self;
    [content addSubview:size_tf];
    self.SizeTextField = size_tf;

    NSPopUpButton *const size_metric = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:false];
    size_metric.translatesAutoresizingMaskIntoConstraints = false;
    size_metric.target = self;
    size_metric.action = @selector(onSearchSettingsUIChanged:);
    add_menu_item(size_metric, NSLocalizedString(@"b", "Find files size unit bytes"), 0);
    add_menu_item(size_metric, NSLocalizedString(@"Kb", "Find files size unit kilobytes"), 1);
    add_menu_item(size_metric, NSLocalizedString(@"Mb", "Find files size unit megabytes"), 2);
    add_menu_item(size_metric, NSLocalizedString(@"Gb", "Find files size unit gigabytes"), 3);
    [content addSubview:size_metric];
    self.SizeMetricPopUp = size_metric;

    NSProgressIndicator *const spinner = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(0., 0., 16., 16.)];
    spinner.translatesAutoresizingMaskIntoConstraints = false;
    spinner.style = NSProgressIndicatorStyleSpinning;
    spinner.controlSize = NSControlSizeSmall;
    spinner.indeterminate = true;
    spinner.displayedWhenStopped = false;
    [content addSubview:spinner];
    self.progressIndicator = spinner;

    // Results table
    NSScrollView *const scroll_view = [[NCPanelOverlayScrollView alloc] initWithFrame:NSZeroRect];
    scroll_view.translatesAutoresizingMaskIntoConstraints = false;
    scroll_view.borderType = NSBezelBorder;
    scroll_view.hasVerticalScroller = true;
    scroll_view.hasHorizontalScroller = true;
    scroll_view.autohidesScrollers = true;

    NSTableView *const tv = [[NSTableView alloc] initWithFrame:NSZeroRect];
    tv.toolTip = @"^I";
    tv.usesAlternatingRowBackgroundColors = true;
    tv.allowsColumnSelection = true;
    tv.allowsMultipleSelection = false;
    tv.gridStyleMask = NSTableViewSolidVerticalGridLineMask;
    tv.intercellSpacing = NSMakeSize(3., 2.);
    tv.columnAutoresizingStyle = NSTableViewLastColumnOnlyAutoresizingStyle;
    tv.target = self;
    tv.doubleAction = @selector(doubleClick:);
    tv.delegate = self;
    tv.dataSource = self;

    auto add_col =
        ^(NSString *ident, NSString *title, CGFloat width, CGFloat min_w, CGFloat max_w, NSTextAlignment align) {
          NSTableColumn *const col = [[NSTableColumn alloc] initWithIdentifier:ident];
          col.title = title;
          col.width = width;
          col.minWidth = min_w;
          col.maxWidth = max_w;
          col.editable = false;
          col.resizingMask = NSTableColumnAutoresizingMask | NSTableColumnUserResizingMask;
          col.headerCell.alignment = align;
          NSTextFieldCell *const data_cell = nc::objc_cast<NSTextFieldCell>(col.dataCell);
          data_cell.alignment = align;
          data_cell.lineBreakMode = NSLineBreakByTruncatingTail;
          col.sortDescriptorPrototype = [NSSortDescriptor sortDescriptorWithKey:ident ascending:YES];
          [tv addTableColumn:col];
        };
    add_col(@"location",
            NSLocalizedString(@"Location", "Find files table column Location"),
            116.,
            40.,
            1000.,
            NSTextAlignmentLeft);
    add_col(@"filename",
            NSLocalizedString(@"Filename", "Find files table column Filename"),
            100.,
            40.,
            1000.,
            NSTextAlignmentLeft);
    add_col(@"size", NSLocalizedString(@"Size", "Find files table column Size"), 60., 60., 60., NSTextAlignmentRight);
    add_col(@"mdate",
            NSLocalizedString(@"Modify time", "Find files table column Modify time"),
            80.,
            80.,
            80.,
            NSTextAlignmentRight);

    scroll_view.documentView = tv;
    [content addSubview:scroll_view];
    self.TableView = tv;

    NSTextField *const looking_in = [NSTextField labelWithString:@""];
    looking_in.translatesAutoresizingMaskIntoConstraints = false;
    looking_in.controlSize = NSControlSizeSmall;
    looking_in.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    looking_in.lineBreakMode = NSLineBreakByTruncatingHead;
    looking_in.enabled = false;
    [looking_in setContentCompressionResistancePriority:100. forOrientation:NSLayoutConstraintOrientationHorizontal];
    [content addSubview:looking_in];
    self.LookingIn = looking_in;

    NSTextField *const found_lbl = [NSTextField labelWithString:NSLocalizedString(@"Items found:", "")];
    found_lbl.translatesAutoresizingMaskIntoConstraints = false;
    found_lbl.controlSize = NSControlSizeSmall;
    found_lbl.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    found_lbl.hidden = true;
    [content addSubview:found_lbl];
    self.itemsFoundLabel = found_lbl;

    NSTextField *const found_cnt = [NSTextField labelWithString:@"0"];
    found_cnt.translatesAutoresizingMaskIntoConstraints = false;
    found_cnt.controlSize = NSControlSizeSmall;
    found_cnt.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    found_cnt.hidden = true;
    [found_cnt setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                        forOrientation:NSLayoutConstraintOrientationHorizontal];
    [content addSubview:found_cnt];
    self.itemsFoundCountLabel = found_cnt;

    auto make_btn = ^(NSString *title, SEL action, NSString *tooltip, NSString *key_eq) {
      NSButton *const btn = [NSButton buttonWithTitle:title target:self action:action];
      btn.translatesAutoresizingMaskIntoConstraints = false;
      btn.bezelStyle = NSBezelStyleRounded;
      if( tooltip )
          btn.toolTip = tooltip;
      if( key_eq )
          btn.keyEquivalent = key_eq;
      [content addSubview:btn];
      return btn;
    };

    NSButton *const panel_btn = make_btn(NSLocalizedString(@"Panel", ""), @selector(OnPanelize:), @"^P", nil);
    NSButton *const view_btn = make_btn(NSLocalizedString(@"View", ""), @selector(OnFileView:), @"^V", nil);
    NSButton *const goto_btn = make_btn(NSLocalizedString(@"Go To", ""), @selector(OnGoToFile:), @"^G", nil);
    NSButton *const search_btn = make_btn(NSLocalizedString(@"Search", ""), @selector(OnSearch:), nil, @"\r");
    NSButton *const close_btn = make_btn(NSLocalizedString(@"Close", ""), @selector(OnClose:), @"\u238B", @"\x1b");

    self.PanelButton = panel_btn;
    self.ViewButton = view_btn;
    self.GoToButton = goto_btn;
    self.SearchButton = search_btn;
    self.CloseButton = close_btn;

    // Key view loop
    mask_sf.nextKeyView = subdirs_cb;
    subdirs_cb.nextKeyView = archives_cb;
    archives_cb.nextKeyView = search_for_popup;
    search_for_popup.nextKeyView = text_sf;
    text_sf.nextKeyView = size_rel;
    size_rel.nextKeyView = size_tf;
    size_tf.nextKeyView = size_metric;
    size_metric.nextKeyView = tv;
    tv.nextKeyView = panel_btn;
    panel_btn.nextKeyView = view_btn;
    view_btn.nextKeyView = goto_btn;
    goto_btn.nextKeyView = search_btn;
    search_btn.nextKeyView = close_btn;
    close_btn.nextKeyView = mask_sf;

    [NSLayoutConstraint activateConstraints:@[
        [mask_sf.topAnchor constraintEqualToAnchor:content.topAnchor constant:20.],
        [mask_sf.centerXAnchor constraintEqualToAnchor:content.centerXAnchor constant:64.],
        [mask_sf.widthAnchor constraintEqualToConstant:250.],

        [mask_lbl.trailingAnchor constraintEqualToAnchor:mask_sf.leadingAnchor constant:-8.],
        [mask_lbl.leadingAnchor constraintGreaterThanOrEqualToAnchor:content.leadingAnchor constant:20.],
        [mask_lbl.firstBaselineAnchor constraintEqualToAnchor:mask_sf.firstBaselineAnchor],

        [warn_lbl.leadingAnchor constraintEqualToAnchor:mask_sf.trailingAnchor constant:8.],
        [warn_lbl.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],
        [warn_lbl.firstBaselineAnchor constraintEqualToAnchor:mask_sf.firstBaselineAnchor],

        [subdirs_cb.topAnchor constraintEqualToAnchor:mask_sf.bottomAnchor constant:4.],
        [subdirs_cb.leadingAnchor constraintEqualToAnchor:mask_sf.leadingAnchor constant:6.],
        [subdirs_cb.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],

        [archives_cb.topAnchor constraintEqualToAnchor:subdirs_cb.bottomAnchor constant:4.],
        [archives_cb.leadingAnchor constraintEqualToAnchor:subdirs_cb.leadingAnchor],
        [archives_cb.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],

        [search_for_popup.topAnchor constraintEqualToAnchor:archives_cb.bottomAnchor constant:4.],
        [search_for_popup.leadingAnchor constraintEqualToAnchor:search_for_lbl.trailingAnchor constant:8.],
        [search_for_popup.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],

        [search_for_lbl.leadingAnchor constraintEqualToAnchor:archives_cb.leadingAnchor],
        [search_for_lbl.firstBaselineAnchor constraintEqualToAnchor:search_for_popup.firstBaselineAnchor],

        [text_sf.topAnchor constraintEqualToAnchor:search_for_popup.bottomAnchor constant:6.],
        [text_sf.leadingAnchor constraintEqualToAnchor:mask_sf.leadingAnchor],
        [text_sf.trailingAnchor constraintEqualToAnchor:mask_sf.trailingAnchor],

        [text_lbl.trailingAnchor constraintEqualToAnchor:text_sf.leadingAnchor constant:-8.],
        [text_lbl.leadingAnchor constraintGreaterThanOrEqualToAnchor:content.leadingAnchor constant:20.],
        [text_lbl.firstBaselineAnchor constraintEqualToAnchor:text_sf.firstBaselineAnchor],

        [size_rel.topAnchor constraintEqualToAnchor:text_sf.bottomAnchor constant:6.],
        [size_rel.leadingAnchor constraintEqualToAnchor:text_sf.leadingAnchor],
        [size_rel.widthAnchor constraintGreaterThanOrEqualToConstant:40.],

        [size_lbl.trailingAnchor constraintEqualToAnchor:size_rel.leadingAnchor constant:-8.],
        [size_lbl.leadingAnchor constraintGreaterThanOrEqualToAnchor:content.leadingAnchor constant:20.],
        [size_lbl.firstBaselineAnchor constraintEqualToAnchor:size_rel.firstBaselineAnchor],

        [size_tf.leadingAnchor constraintEqualToAnchor:size_rel.trailingAnchor constant:8.],
        [size_tf.firstBaselineAnchor constraintEqualToAnchor:size_rel.firstBaselineAnchor],
        [size_tf.widthAnchor constraintEqualToConstant:60.],

        [size_metric.leadingAnchor constraintEqualToAnchor:size_tf.trailingAnchor constant:8.],
        [size_metric.centerYAnchor constraintEqualToAnchor:size_rel.centerYAnchor],
        [size_metric.widthAnchor constraintGreaterThanOrEqualToConstant:52.],
        [size_metric.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],

        [spinner.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [spinner.centerYAnchor constraintEqualToAnchor:size_metric.centerYAnchor],

        [scroll_view.topAnchor constraintEqualToAnchor:size_rel.bottomAnchor constant:16.],
        [scroll_view.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [scroll_view.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [scroll_view.widthAnchor constraintGreaterThanOrEqualToConstant:100.],
        [scroll_view.heightAnchor constraintGreaterThanOrEqualToConstant:100.],

        [looking_in.leadingAnchor constraintEqualToAnchor:scroll_view.leadingAnchor],
        [looking_in.trailingAnchor constraintEqualToAnchor:scroll_view.trailingAnchor],

        [found_lbl.topAnchor constraintEqualToAnchor:looking_in.bottomAnchor constant:4.],
        [found_lbl.leadingAnchor constraintEqualToAnchor:scroll_view.leadingAnchor],
        [found_lbl.firstBaselineAnchor constraintEqualToAnchor:view_btn.firstBaselineAnchor],

        [found_cnt.leadingAnchor constraintEqualToAnchor:found_lbl.trailingAnchor constant:4.],
        [found_cnt.firstBaselineAnchor constraintEqualToAnchor:found_lbl.firstBaselineAnchor],
        [found_cnt.widthAnchor constraintGreaterThanOrEqualToConstant:20.],

        [panel_btn.leadingAnchor constraintGreaterThanOrEqualToAnchor:found_cnt.trailingAnchor constant:8.],
        [panel_btn.firstBaselineAnchor constraintEqualToAnchor:search_btn.firstBaselineAnchor],
        [panel_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],

        [view_btn.leadingAnchor constraintEqualToAnchor:panel_btn.trailingAnchor constant:12.],
        [view_btn.firstBaselineAnchor constraintEqualToAnchor:search_btn.firstBaselineAnchor],
        [view_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],

        [goto_btn.leadingAnchor constraintEqualToAnchor:view_btn.trailingAnchor constant:12.],
        [goto_btn.firstBaselineAnchor constraintEqualToAnchor:search_btn.firstBaselineAnchor],
        [goto_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],

        [search_btn.topAnchor constraintEqualToAnchor:scroll_view.bottomAnchor constant:20.],
        [search_btn.leadingAnchor constraintEqualToAnchor:goto_btn.trailingAnchor constant:12.],
        [search_btn.firstBaselineAnchor constraintEqualToAnchor:close_btn.firstBaselineAnchor],
        [search_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],

        [close_btn.leadingAnchor constraintEqualToAnchor:search_btn.trailingAnchor constant:12.],
        [close_btn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [close_btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20.],
        [close_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],
    ]];

    win.initialFirstResponder = mask_sf;
    self.window = win;
}

- (void)dealloc
{
    nc::panel::StoreFindFilesMasks(StateConfig(), g_StateMaskHistory, m_MaskHistory);
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)windowDidLoad
{
    [super windowDidLoad];

    self.TableView.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
    [self.TableView sizeToFit];

    self.ArrayController.sortDescriptors = @[
        [NSSortDescriptor sortDescriptorWithKey:@"location" ascending:YES],
        [NSSortDescriptor sortDescriptorWithKey:@"filename" ascending:YES],
        [NSSortDescriptor sortDescriptorWithKey:@"size" ascending:YES],
        [NSSortDescriptor sortDescriptorWithKey:@"mdate" ascending:YES]
    ];
    self.TableView.sortDescriptors = self.ArrayController.sortDescriptors;

    [self updateMasksMenu];
    [self updateMaskSearchFieldPrompt];
    nc::objc_cast<NSSearchFieldCell>(self.maskSearchField.cell).cancelButtonCell = nil;
    self.maskSearchField.stringValue = @"*";

    [self updateTextMenu];
    nc::objc_cast<NSSearchFieldCell>(self.textSearchField.cell).cancelButtonCell = nil;

    // wire up the hotkeys
    NCSheetWithHotkeys *sheet = static_cast<NCSheetWithHotkeys *>(self.window);
    sheet.onCtrlT = [sheet makeFocusHotkey:self.textSearchField];
    sheet.onCtrlM = [sheet makeFocusHotkey:self.maskSearchField];
    sheet.onCtrlS = [sheet makeFocusHotkey:self.SizeTextField];
    sheet.onCtrlI = [sheet makeFocusHotkey:self.TableView];
    sheet.onCtrlP = [sheet makeClickHotkey:self.PanelButton];
    sheet.onCtrlG = [sheet makeClickHotkey:self.GoToButton];
    sheet.onCtrlV = [sheet makeClickHotkey:self.ViewButton];

    [self syncUIState];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *) [[maybe_unused]] _table_view
{
    return static_cast<NSInteger>([self.ArrayController.arrangedObjects count]);
}

- (id)tableView:(NSTableView *) [[maybe_unused]] _table_view
    objectValueForTableColumn:(NSTableColumn *)_table_column
                          row:(NSInteger)_row
{
    NSArray *const arranged = self.ArrayController.arrangedObjects;
    if( _row < 0 || static_cast<NSUInteger>(_row) >= arranged.count )
        return nil;
    FindFilesSheetFoundItem *const item = arranged[_row];
    NSString *const ident = _table_column.identifier;
    if( [ident isEqualToString:@"location"] )
        return item.location;
    if( [ident isEqualToString:@"filename"] )
        return item.filename;
    if( [ident isEqualToString:@"size"] )
        return [m_SizeTransformer transformedValue:@(item.size)];
    if( [ident isEqualToString:@"mdate"] )
        return [m_TimeTransformer transformedValue:@(item.mdate)];
    return nil;
}

- (void)tableView:(NSTableView *)_table_view
    sortDescriptorsDidChange:(NSArray<NSSortDescriptor *> *) [[maybe_unused]] _old_descriptors
{
    self.ArrayController.sortDescriptors = _table_view.sortDescriptors;
    [self.ArrayController rearrangeObjects];
    [_table_view reloadData];
    [self refreshFocusedItemFromSelection];
}

- (BOOL)validateMenuItem:(NSMenuItem *)item
{
    try {
        if( item.action == @selector(OnFileInternalBigViewCommand:) )
            return [self Predicate_OnFileInternalBigViewCommand];
    } catch( const std::exception &e ) {
        std::cout << "Exception caught: " << e.what() << '\n';
    } catch( ... ) {
        std::cout << "Caught an unhandled exception!" << '\n';
    }
    return true;
}

- (IBAction)OnClose:(id) [[maybe_unused]] _sender
{
    if( NSEvent *ev = NSApp.currentEvent )
        if( ev.type == NSEventTypeKeyDown && [self searchIsRunning] ) {
            // Close was triggered by Esc hotkey. just stop current search and don't close the
            // dialog
            [self stopSearch];
            return;
        }

    m_SearchGeneration.fetch_add(1, std::memory_order_acq_rel);
    [m_BatchDrainTimer invalidate];
    m_BatchDrainTimer = nil;
    [m_LookingInPathUpdateTimer invalidate];
    m_LookingInPathUpdateTimer = nil;
    [self stopSearch];
    [self waitForSearch];
    self.searchingNow = false;
    m_OnPanelize = nullptr;
    [self endSheet:NSModalResponseOK];
}

- (bool)searchIsRunning
{
    const std::lock_guard lock{m_EngineMutex};
    if( m_ParallelFileSearch && m_ParallelFileSearch->IsRunning() )
        return true;
    if( m_ParallelContentSearch && m_ParallelContentSearch->IsRunning() )
        return true;
    return m_FileSearch->IsRunning();
}

- (void)stopSearch
{
    const std::lock_guard lock{m_EngineMutex};
    if( m_ParallelFileSearch )
        m_ParallelFileSearch->Stop();
    if( m_ParallelContentSearch )
        m_ParallelContentSearch->Stop();
    m_FileSearch->Stop();
}

- (void)waitForSearch
{
    std::unique_ptr<nc::core::ParallelFileSearch> pf;
    std::unique_ptr<nc::core::ParallelContentSearch> pc;
    {
        const std::lock_guard lock{m_EngineMutex};
        pf = std::move(m_ParallelFileSearch);
        pc = std::move(m_ParallelContentSearch);
    }
    if( pf )
        pf->Wait();
    if( pc )
        pc->Wait();
    m_FileSearch->Wait();
}

- (void)onSearchFinishedForGeneration:(uint64_t)_generation
{
    dispatch_assert_background_queue();
    m_StatGroup.Wait();
    m_StatQueue.Wait();

    [self drainBatchForGeneration:_generation];
    m_BatchQueue.Wait();
    m_StatQueue.Wait();

    dispatch_to_main_queue([=] {
        if( m_SearchGeneration.load(std::memory_order_acquire) != _generation )
            return;
        [m_BatchDrainTimer invalidate];
        m_BatchDrainTimer = nil;
        self.searchingNow = false;
        self.ArrayController.automaticallyRearrangesObjects = YES;
        [self.ArrayController rearrangeObjects];
        [self.TableView reloadData];
        [self syncUIState];

        [m_LookingInPathUpdateTimer invalidate];
        m_LookingInPathUpdateTimer = nil;
        self.LookingIn.stringValue = @"";

        if( m_FoundItems.count > 0 ) {
            [self.window makeFirstResponder:self.TableView];
            [self.TableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:false];
        }
        [self refreshFocusedItemFromSelection];

        [self setupReturnKey];
    });
}

- (int)searchOptionsFromUI
{
    int search_options = 0;
    if( self.SearchInSubDirsButton.intValue )
        search_options |= SearchForFiles::Options::GoIntoSubDirs;
    switch( self.searchForPopup.selectedTag ) {
        case 1:
            search_options |= SearchForFiles::Options::SearchForFiles;
            break;
        case 2:
            search_options |= SearchForFiles::Options::SearchForDirs;
            break;
        default:
            search_options |= SearchForFiles::Options::SearchForDirs | SearchForFiles::Options::SearchForFiles;
    }
    if( self.SearchInArchivesButton.intValue )
        search_options |= SearchForFiles::Options::LookInArchives;
    return search_options;
}

- (SearchForFiles::FilterSize)searchFilterSizeFromUI
{
    NSString *const raw = self.SizeTextField ? self.SizeTextField.stringValue : self.SizeTextFieldValue;
    uint64_t value = raw.integerValue;
    switch( self.SizeMetricPopUp.selectedTag ) {
        case 1:
            value *= 1024ULL;
            break;
        case 2:
            value *= 1024ULL * 1024ULL;
            break;
        case 3:
            value *= 1024ULL * 1024ULL * 1024ULL;
            break;
        default:
            break;
    }
    SearchForFiles::FilterSize filter_size;
    if( self.SizeRelationPopUp.selectedTag == 0 ) // "≥"
        filter_size.min = value;
    else if( self.SizeRelationPopUp.selectedTag == 2 ) // "≤"
        filter_size.max = value;
    else if( self.SizeRelationPopUp.selectedTag == 1 ) // "="
        filter_size.min = filter_size.max = value;
    return filter_size;
}

// The parallel engines only cover the native filesystem and the filters they can express; every
// other combination (archives, network hosts, non-UTF-8 text, "not containing", size filtering
// together with a content query) stays with SearchForFiles.
- (bool)canUseParallelSearchWithContent:(bool)_has_content
{
    if( !GlobalConfig().GetBool("filePanel.general.parallelSearch") )
        return false;
    if( !m_Host || !m_Host->IsNativeFS() )
        return false;
    const int options = [self searchOptionsFromUI];
    if( (options & SearchForFiles::Options::LookInArchives) != 0 )
        return false;
    if( _has_content ) {
        if( m_TextSearchEncoding != nc::utility::Encoding::ENCODING_UTF8 )
            return false;
        if( m_NotContainingTextSearch )
            return false;
        const SearchForFiles::FilterSize size = [self searchFilterSizeFromUI];
        if( size.min != 0 || size.max != std::numeric_limits<uint64_t>::max() )
            return false;
        // ParallelContentSearch uses ASCII case folding and ASCII word-boundary checks; delegate
        // non-ASCII UTF-8 queries to SearchForFiles for full Unicode case-insensitive / whole-word matching.
        if( !m_CaseSensitiveTextSearch || m_WholePhraseTextSearch ) {
            const auto text_query = self.textSearchField.stringValue ? self.textSearchField.stringValue : @"";
            const std::string utf8_query = text_query.fileSystemRepresentationSafe;
            for( const unsigned char ch : utf8_query ) {
                if( ch >= 0x80 )
                    return false;
            }
        }
    }
    return true;
}

- (bool)
    startParallelSearchWithMask:(const std::string &)_mask
                       maskType:(nc::utility::FileMask::Type)_mask_type
                     hasContent:(bool)_has_content
                         option:(int)_options
                     foundBlock:
                         (const std::function<void(std::string_view, const char *, VFSHost &, CFRange, const VFSStat *)>
                              &)_found
                    finishBlock:(const std::function<void()> &)_finish
                 lookingInBlock:(const std::function<void(const char *, VFSHost &)> &)_looking_in
{
    const VFSHostPtr host = m_Host;
    const bool go_into_subdirs = (_options & SearchForFiles::Options::GoIntoSubDirs) != 0;
    nc::core::ParallelFileSearch::LookInCallback look_in;
    if( _looking_in )
        look_in = [host, _looking_in](const std::string &_dir) { _looking_in(_dir.c_str(), *host); };

    if( _has_content ) {
        const auto text_query = self.textSearchField.stringValue ? self.textSearchField.stringValue : @"";
        nc::core::ParallelContentSearch::Filter filter;
        filter.text = text_query.fileSystemRepresentationSafe;
        filter.filename_mask = _mask;
        filter.filename_mask_type = _mask_type;
        filter.case_sensitive = m_CaseSensitiveTextSearch;
        filter.whole_phrase = m_WholePhraseTextSearch;
        filter.go_into_subdirs = go_into_subdirs;

        auto engine = std::make_unique<nc::core::ParallelContentSearch>();
        auto *const engine_ptr = engine.get();
        {
            const std::lock_guard lock{m_EngineMutex};
            m_ParallelContentSearch = std::move(engine);
        }
        const auto found = [host, _found](const nc::core::ParallelContentSearch::Hit &_hit) {
            _found(_hit.name,
                   _hit.dir_path.c_str(),
                   *host,
                   CFRangeMake(static_cast<CFIndex>(_hit.offset), static_cast<CFIndex>(_hit.bytes_len)),
                   _hit.has_stat ? &_hit.st : nullptr);
        };
        const bool ok = engine_ptr->Go(m_Path, filter, found, _finish, look_in);
        if( !ok ) {
            const std::lock_guard lock{m_EngineMutex};
            m_ParallelContentSearch.reset();
        }
        return ok;
    }

    nc::core::ParallelFileSearch::Filter filter;
    filter.mask = _mask;
    filter.mask_type = _mask_type;
    filter.search_files = (_options & SearchForFiles::Options::SearchForFiles) != 0;
    filter.search_dirs = (_options & SearchForFiles::Options::SearchForDirs) != 0;
    filter.go_into_subdirs = go_into_subdirs;
    const SearchForFiles::FilterSize size = [self searchFilterSizeFromUI];
    if( size.min != 0 )
        filter.min_size = size.min;
    if( size.max != std::numeric_limits<uint64_t>::max() )
        filter.max_size = size.max;

    auto engine = std::make_unique<nc::core::ParallelFileSearch>();
    auto *const engine_ptr = engine.get();
    {
        const std::lock_guard lock{m_EngineMutex};
        m_ParallelFileSearch = std::move(engine);
    }
    const auto found = [host, _found](const nc::core::ParallelFileSearch::Hit &_hit) {
        _found(_hit.name, _hit.dir_path.c_str(), *host, CFRangeMake(-1, 0), _hit.has_stat ? &_hit.st : nullptr);
    };
    const bool ok = engine_ptr->Go(m_Path, filter, found, _finish, look_in);
    if( !ok ) {
        const std::lock_guard lock{m_EngineMutex};
        m_ParallelFileSearch.reset();
    }
    return ok;
}

- (IBAction)OnSearch:(id) [[maybe_unused]] _sender
{
    using nc::utility::FileMask;
    if( [self searchIsRunning] ) {
        [self stopSearch];
        return;
    }

    // Reclaim any finished previous parallel engines and invalidate stale timers before launching a new search.
    [m_BatchDrainTimer invalidate];
    m_BatchDrainTimer = nil;
    [m_LookingInPathUpdateTimer invalidate];
    m_LookingInPathUpdateTimer = nil;
    [self waitForSearch];
    const uint64_t search_gen = m_SearchGeneration.fetch_add(1, std::memory_order_acq_rel) + 1;

    NSRange range_all = NSMakeRange(0, [self.ArrayController.arrangedObjects count]);
    [self.ArrayController removeObjectsAtArrangedObjectIndexes:[NSIndexSet indexSetWithIndexesInRange:range_all]];
    [self.TableView reloadData];
    self.focusedItem = nil;
    self.focusedItemIsReg = false;
    [self syncUIState];
    m_QueuedResultsCount.store(0, std::memory_order_relaxed);
    m_BatchQueue.Run([self] { [m_FoundItemsBatch removeAllObjects]; });
    m_BatchQueue.Wait();

    // by default - clear any all filter
    m_FileSearch->ClearFilters();

    // set the filename filter if any is specified
    const auto filename_mask = [self filenameEffectiveMask];
    const auto filename_mask_type = [self filenameMaskType];
    if( !filename_mask.empty() ) {
        m_FileSearch->SetFilterName(FileMask{filename_mask, filename_mask_type});

        // memorize the query
        FindFilesMask history_entry;
        history_entry.string = filename_mask;
        history_entry.type = m_RegexSearch ? nc::panel::FindFilesMask::RegEx : nc::panel::FindFilesMask::Classic;
        [self insertFindFilesMaskIntoHistory:history_entry];
    }

    const auto text_query = self.textSearchField.stringValue ? self.textSearchField.stringValue : @"";
    if( text_query.length ) {
        SearchForFiles::FilterContent filter_content;
        filter_content.text = text_query.fileSystemRepresentationSafe;
        filter_content.encoding = m_TextSearchEncoding;
        filter_content.case_sensitive = m_CaseSensitiveTextSearch;
        filter_content.whole_phrase = m_WholePhraseTextSearch;
        filter_content.not_containing = m_NotContainingTextSearch;
        m_FileSearch->SetFilterContent(filter_content);

        // memorize the query
        m_TextHistory->insert_unique(filter_content.text);
    }

    m_FileSearch->SetFilterSize(self.searchFilterSizeFromUI);

    const std::string base_rel_prefix = fmt::format("{}{}", m_Host->JunctionPath(), m_Path);
    auto found_with_stat_callback = [=](std::string_view _filename,
                                        const char *_in_path,
                                        VFSHost &_in_host,
                                        CFRange _cont_pos,
                                        const VFSStat *_known_stat) {
        const size_t total_queued = m_QueuedResultsCount.fetch_add(1, std::memory_order_relaxed) + 1;
        if( total_queued > static_cast<size_t>(g_MaximumSearchResults) ) {
            [self stopSearch];
            return;
        }

        FindFilesSheetControllerFoundItem it;
        it.host = _in_host.SharedPtr();
        it.filename = _filename;
        it.dir_path = ensure_no_tr_slash(_in_path);
        it.full_filename = ensure_tr_slash(_in_path) + it.filename;
        it.content_pos = _cont_pos;
        it.rel_path = to_relative_path(it.host, ensure_tr_slash(_in_path), base_rel_prefix);

        if( _known_stat != nullptr ) {
            it.st = *_known_stat;
            FindFilesSheetFoundItem *const item = [[FindFilesSheetFoundItem alloc] initWithFoundItem:std::move(it)];
            m_BatchQueue.Run([self, item] { [m_FoundItemsBatch addObject:item]; });
        }
        else {
            auto stat_block = [self, it = std::move(it)]() mutable {
                it.st = it.host->Stat(it.full_filename, 0).value_or(VFSStat{});
                FindFilesSheetFoundItem *const item = [[FindFilesSheetFoundItem alloc] initWithFoundItem:std::move(it)];
                m_BatchQueue.Run([self, item] { [m_FoundItemsBatch addObject:item]; });
            };

            if( _in_host.IsNativeFS() )
                m_StatGroup.Run(std::move(stat_block));
            else
                m_StatQueue.Run(std::move(stat_block));
        }

        if( total_queued >= static_cast<size_t>(g_MaximumSearchResults) )
            [self stopSearch];
    };
    auto found_callback = [=](std::string_view _filename, const char *_in_path, VFSHost &_in_host, CFRange _cont_pos) {
        found_with_stat_callback(_filename, _in_path, _in_host, _cont_pos, nullptr);
    };
    auto finish_callback = [self, search_gen] { [self onSearchFinishedForGeneration:search_gen]; };
    auto lookin_in_callback = [=](const char *_path, VFSHost &_in_host) {
        auto verbose_path = _in_host.MakePathVerbose(_path);
        const auto lock = std::lock_guard{m_LookingInPathGuard};
        m_LookingInPath = std::move(verbose_path);
    };
    auto spawn_archive_callback = [=](const char *_for_path, VFSHost &_in_host) -> VFSHostPtr {
        return [self spawnArchiveFromPath:_for_path inVFS:_in_host.SharedPtr()];
    };
    // The options, the filters and the host decide which implementation runs. Both feed the same
    // found/finish/looking-in callbacks, so the rest of the dialog doesn't care.
    const bool use_parallel = [self canUseParallelSearchWithContent:(text_query.length != 0)];
    if( std::getenv("NC_PERF_LOG") != nullptr ) {
        try {
            const std::string line =
                fmt::format("[perf] findfiles engine={} content={} mask={}",
                            use_parallel ? "parallel" : "vfs",
                            text_query.length != 0,
                            filename_mask.empty() ? std::string_view{"<any>"} : std::string_view{filename_mask});
            std::fwrite(line.data(), 1, line.size(), stderr);
            std::fputc('\n', stderr);
        } catch( ... ) {
        }
    }
    bool started = false;
    if( use_parallel ) {
        started = [self startParallelSearchWithMask:(filename_mask.empty() ? std::string{} : std::string{filename_mask})
                                           maskType:filename_mask_type
                                         hasContent:(text_query.length != 0)
                                             option:self.searchOptionsFromUI
                                         foundBlock:found_with_stat_callback
                                        finishBlock:finish_callback
                                     lookingInBlock:lookin_in_callback];
    }
    else {
        started = m_FileSearch->Go(m_Path,
                                   m_Host,
                                   self.searchOptionsFromUI,
                                   std::move(found_callback),
                                   std::move(finish_callback),
                                   std::move(lookin_in_callback),
                                   std::move(spawn_archive_callback));
    }
    self.searchingNow = started;
    if( started ) {
        self.didAnySearchStarted = true;
        m_UIChanged = false;
        self.ArrayController.automaticallyRearrangesObjects = NO;
        m_BatchDrainTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 // 0.5 sec update
                                                             target:self
                                                           selector:@selector(UpdateByTimer:)
                                                           userInfo:nil
                                                            repeats:YES];
        [m_BatchDrainTimer setDefaultTolerance];

        m_LookingInPathUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:0.1 // 0.1 sec update
                                                                      target:self
                                                                    selector:@selector(updateLookingInByTimer:)
                                                                    userInfo:nil
                                                                     repeats:YES];
        [m_LookingInPathUpdateTimer setDefaultTolerance];
    }
}

- (VFSHostPtr)spawnArchiveFromPath:(const char *)_path inVFS:(const VFSHostPtr &)_host
{
    const std::string_view extension = nc::utility::PathManip::Extension(_path);
    if( extension.empty() )
        return nullptr;

    if( !nc::panel::IsExtensionInArchivesWhitelist(extension) )
        return nullptr;

    auto host =
        nc::vfs::VFSArchiveProxy::OpenFileAsArchive(_path, _host, nullptr, [&] { return m_FileSearch->IsStopped(); });
    if( host )
        if( self.vfsInstanceManager )
            self.vfsInstanceManager->TameVFS(host);

    return host;
}

- (void)updateLookingInByTimer:(NSTimer *) [[maybe_unused]] theTimer
{
    NSString *new_title;
    {
        auto lock = std::lock_guard{m_LookingInPathGuard};
        new_title = [NSString stringWithUTF8StdString:m_LookingInPath];
    }
    self.LookingIn.stringValue = new_title;
}

- (void)drainBatchForGeneration:(uint64_t)_generation
{
    m_BatchQueue.Run([=] {
        if( m_FoundItemsBatch.count == 0 )
            return; // nothing to add

        NSArray *const temp = m_FoundItemsBatch;
        m_FoundItemsBatch = [[NSMutableArray alloc] initWithCapacity:4096];

        dispatch_to_main_queue([=] {
            if( m_SearchGeneration.load(std::memory_order_acquire) != _generation )
                return;
            [self.ArrayController addObjects:temp];
            [self.TableView reloadData];
            [self syncUIState];
        });
    });
}

- (void)UpdateByTimer:(NSTimer *) [[maybe_unused]] theTimer
{
    [self drainBatchForGeneration:m_SearchGeneration.load(std::memory_order_acquire)];
}

- (const FindFilesSheetControllerFoundItem *)selectedItem
{
    if( m_DoubleClickedItem == nil )
        return nullptr;
    return &m_DoubleClickedItem.data;
}

- (IBAction)doubleClick:(id) [[maybe_unused]] table
{
    NSInteger row = [self.TableView clickedRow];
    if( row < 0 || row >= self.TableView.numberOfRows )
        return;
    FindFilesSheetFoundItem *item = [self.ArrayController.arrangedObjects objectAtIndex:row];
    m_DoubleClickedItem = item;
    [self OnClose:self];
}

- (void)refreshFocusedItemFromSelection
{
    NSInteger row = [self.TableView selectedRow];
    if( row >= 0 && static_cast<NSUInteger>(row) < [self.ArrayController.arrangedObjects count] ) {
        id selected_object = [self.ArrayController.arrangedObjects objectAtIndex:row];
        self.focusedItem = nc::objc_cast<FindFilesSheetFoundItem>(selected_object);
    }
    else {
        self.focusedItem = nil;
    }

    if( self.focusedItem ) {
        self.focusedItemIsReg = (self.focusedItem.data.st.mode & S_IFMT) == S_IFREG;
    }
    else {
        self.focusedItemIsReg = false;
    }
}

- (void)tableViewSelectionDidChange:(NSNotification *) [[maybe_unused]] aNotification
{
    [self refreshFocusedItemFromSelection];
}

- (IBAction)OnGoToFile:(id) [[maybe_unused]] sender
{
    if( self.focusedItem ) {
        m_DoubleClickedItem = self.focusedItem;
        [self OnClose:self];
    }
}

- (bool)Predicate_OnFileInternalBigViewCommand
{
    return self.ViewButton.enabled;
}

- (IBAction)OnFileInternalBigViewCommand:(id)sender
{
    [self OnFileView:sender];
}

- (IBAction)OnFileView:(id) [[maybe_unused]] sender
{
    dispatch_assert_main_queue();
    if( m_OnView == nullptr )
        return;

    const auto row_index = self.TableView.selectedRow;
    if( row_index < 0 )
        return;

    const auto found_item =
        nc::objc_cast<FindFilesSheetFoundItem>([self.ArrayController.arrangedObjects objectAtIndex:row_index]);

    const FindFilesSheetControllerFoundItem &data = found_item.data;

    auto request = FindFilesSheetViewRequest{};
    request.vfs = data.host;
    request.path = data.full_filename;
    request.sender = self;
    if( data.content_pos.location >= 0 ) {
        request.content_mark.emplace();
        request.content_mark->bytes_offset = data.content_pos.location;
        request.content_mark->bytes_length = data.content_pos.length;
        request.content_mark->search_term = self.textSearchField.stringValue.UTF8String;
    }
    m_OnView(request);
}

// Workaround about combox' menu forcing Search by selecting item from list with Return key
- (void)comboBoxWillPopUp:(NSNotification *) [[maybe_unused]] notification
{
    [self clearReturnKey];
}

- (void)comboBoxWillDismiss:(NSNotification *) [[maybe_unused]] notification
{
    using namespace std::literals;
    dispatch_to_main_queue_after(10ms, [=] { [self setupReturnKey]; });
}

- (void)controlTextDidChange:(NSNotification *)_notification
{
    if( nc::objc_cast<NSTextField>(_notification.object) == self.SizeTextField )
        self.SizeTextFieldValue = self.SizeTextField.stringValue ?: @"";

    [self onSearchSettingsUIChanged:_notification.object];
}

- (IBAction)onSearchSettingsUIChanged:(id) [[maybe_unused]] sender
{
    m_UIChanged = true;

    // validate the mask string
    const auto filename_mask = [self filenameEffectiveMask];
    const auto filename_mask_type = [self filenameMaskType];
    self.filenameMaskIsOk = nc::utility::FileMask::Validate(filename_mask, filename_mask_type);

    [self setupReturnKey];
}

- (nc::utility::FileMask::Type)filenameMaskType
{
    return m_RegexSearch ? nc::utility::FileMask::Type::RegEx : nc::utility::FileMask::Type::Mask;
}

- (std::string)filenameEffectiveMask
{
    //    const auto search_fied_value = self.maskSearchFieldValue;

    const auto search_fied_value = self.maskSearchField.stringValue;

    auto query = search_fied_value != nil ? std::string(search_fied_value.UTF8String) : std::string{};
    if( query.empty() )
        return {};
    if( m_RegexSearch ) {
        return query;
    }
    else {
        // expand simple requests, like "system", into "*system*"
        return nc::utility::FileMask::IsWildCard(query) ? query : nc::utility::FileMask::ToFilenameWildCard(query);
    }
}

- (IBAction)OnPanelize:(id) [[maybe_unused]] sender
{
    if( m_OnPanelize ) {
        std::vector<nc::vfs::VFSPath> results;
        for( FindFilesSheetFoundItem *item in self.ArrayController.arrangedObjects ) {
            auto &data = item.data;
            results.emplace_back(data.host, data.full_filename);
        }

        if( !results.empty() )
            m_OnPanelize(results);
    }

    [self OnClose:self];
}

- (void)setupReturnKey
{
    dispatch_assert_main_queue();

    [self clearReturnKey];

    if( m_FoundItems.count > 0 && !m_UIChanged ) {
        self.GoToButton.keyEquivalent = @"\r";
    }
    else {
        // either never searched or didn't find anything
        self.SearchButton.keyEquivalent = @"\r";
    }
}

- (void)clearReturnKey
{
    dispatch_assert_main_queue();
    self.SearchButton.keyEquivalent = @"";
    self.GoToButton.keyEquivalent = @"";
}

- (BOOL)tableView:(NSTableView *) [[maybe_unused]] tableView
    shouldTypeSelectForEvent:(NSEvent *)event
     withCurrentSearchString:(NSString *) [[maybe_unused]] searchString
{
    if( event.charactersIgnoringModifiers.length == 1 &&
        [event.charactersIgnoringModifiers characterAtIndex:0] == 0x20 ) {
        // treat Spacebar as View button
        dispatch_to_main_queue([=] { [self OnFileView:self]; });
        return false;
    }
    return true;
}

- (void)updateMasksMenu
{
    self.maskSearchField.searchMenuTemplate = [self buildMasksMenu];
}

- (void)updateTextMenu
{
    self.textSearchField.searchMenuTemplate = [self buildTextMenu];
}

- (NSMenu *)buildMasksMenu
{
    const auto menu = [[NSMenu alloc] initWithTitle:@""];

    [menu addItemWithTitle:NSLocalizedString(@"Options", "") action:nil keyEquivalent:@""];

    const auto regex = [menu addItemWithTitle:NSLocalizedString(@"Regular Expression", "")
                                       action:@selector(onMaskMenuRegExOptionClicked:)
                                keyEquivalent:@""];
    regex.state = m_RegexSearch ? NSControlStateValueOn : NSControlStateValueOff;
    regex.indentationLevel = 1;

    if( !m_MaskHistory.empty() ) {
        [menu addItem:NSMenuItem.separatorItem];
        [menu addItemWithTitle:NSLocalizedString(@"Recent Searches", "") action:nil keyEquivalent:@""];
        long query_index = 0;
        for( const auto &query : m_MaskHistory ) {
            NSString *title = @"";
            if( query.type == FindFilesMask::Classic ) {
                title = [NSString
                    stringWithFormat:NSLocalizedString(@"Mask \u201c%@\u201d", "Find file masks history - plain mask"),
                                     [NSString stringWithUTF8StdString:query.string]];
            }
            else if( query.type == FindFilesMask::RegEx ) {
                title = [NSString
                    stringWithFormat:NSLocalizedString(@"RegEx \u201c%@\u201d", "Find file masks history - regex"),
                                     [NSString stringWithUTF8StdString:query.string]];
            }
            auto item = [menu addItemWithTitle:title
                                        action:@selector(onMaskMenuHistoryEntryClicked:)
                                 keyEquivalent:@""];
            item.indentationLevel = 1;
            item.tag = query_index;
            ++query_index;
        }
        [menu addItem:NSMenuItem.separatorItem];
        [menu addItemWithTitle:NSLocalizedString(@"Clear Recents", "")
                        action:@selector(onMaskMenuClearRecentsClicked:)
                 keyEquivalent:@""];
    }

    return menu;
}

- (NSMenu *)buildTextMenu
{
    const auto menu = [[NSMenu alloc] initWithTitle:@""];

    [menu addItemWithTitle:NSLocalizedString(@"Options", "") action:nil keyEquivalent:@""];

    const auto case_sensitive = [menu addItemWithTitle:NSLocalizedString(@"Case Sensitive", "")
                                                action:@selector(onTextMenuCaseSensitiveClicked:)
                                         keyEquivalent:@""];
    case_sensitive.state = m_CaseSensitiveTextSearch ? NSControlStateValueOn : NSControlStateValueOff;
    case_sensitive.indentationLevel = 1;

    const auto whole_phrase = [menu addItemWithTitle:NSLocalizedString(@"Whole Phrase", "")
                                              action:@selector(onTextMenuWholePhraseClicked:)
                                       keyEquivalent:@""];
    whole_phrase.state = m_WholePhraseTextSearch ? NSControlStateValueOn : NSControlStateValueOff;
    whole_phrase.indentationLevel = 1;

    const auto not_containing = [menu addItemWithTitle:NSLocalizedString(@"Not Containing", "")
                                                action:@selector(onTextMenuNotContainingClicked:)
                                         keyEquivalent:@""];
    not_containing.state = m_NotContainingTextSearch ? NSControlStateValueOn : NSControlStateValueOff;
    not_containing.indentationLevel = 1;

    const auto encoding_menu = [[NSMenu alloc] initWithTitle:@""];
    for( const auto &i : nc::utility::LiteralEncodingsList() ) {
        auto item = [encoding_menu addItemWithTitle:(__bridge NSString *)i.second
                                             action:@selector(onTextMenuEncodingClicked:)
                                      keyEquivalent:@""];
        item.tag = std::to_underlying(i.first);
        if( i.first == m_TextSearchEncoding )
            item.state = NSControlStateValueOn;
    }
    const auto encoding_menu_item = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Encoding", "")
                                                               action:nil
                                                        keyEquivalent:@""];
    encoding_menu_item.submenu = encoding_menu;
    encoding_menu_item.indentationLevel = 1;
    [menu addItem:encoding_menu_item];

    if( !m_TextHistory->empty() ) {
        [menu addItem:NSMenuItem.separatorItem];
        [menu addItemWithTitle:NSLocalizedString(@"Recent Searches", "") action:nil keyEquivalent:@""];
        long text_index = 0;
        for( const auto &text : *m_TextHistory ) {
            auto item = [menu addItemWithTitle:[NSString stringWithUTF8StdString:text]
                                        action:@selector(onTextMenuHistoryEntryClicked:)
                                 keyEquivalent:@""];
            item.indentationLevel = 1;
            item.tag = text_index;
            ++text_index;
        }
        [menu addItem:NSMenuItem.separatorItem];
        [menu addItemWithTitle:NSLocalizedString(@"Clear Recents", "")
                        action:@selector(onTextMenuClearRecentsClicked:)
                 keyEquivalent:@""];
    }
    return menu;
}

- (void)onTextMenuEncodingClicked:(id)_sender
{
    if( auto item = nc::objc_cast<NSMenuItem>(_sender) ) {
        m_TextSearchEncoding = static_cast<nc::utility::Encoding>(item.tag);
        [self updateTextMenu];
        [self onSearchSettingsUIChanged:_sender];
    }
}

- (void)onTextMenuHistoryEntryClicked:(id) [[maybe_unused]] _sender
{
    const auto item = nc::objc_cast<NSMenuItem>(_sender);
    if( !item )
        return;
    const auto tag = item.tag;
    if( tag < 0 || static_cast<size_t>(tag) >= m_TextHistory->size() )
        return;
    const auto history_entry = m_TextHistory->at(tag);
    [self.textSearchField setStringValue:[NSString stringWithUTF8StdString:history_entry]];
    [self onSearchSettingsUIChanged:_sender];
}

- (void)onTextMenuClearRecentsClicked:(id) [[maybe_unused]] _sender
{
    m_TextHistory->clear();
    [self updateTextMenu];
}

- (void)onTextMenuCaseSensitiveClicked:(id)_sender
{
    m_CaseSensitiveTextSearch = !m_CaseSensitiveTextSearch;
    [self updateTextMenu];
    [self onSearchSettingsUIChanged:_sender];
}

- (void)onTextMenuWholePhraseClicked:(id) [[maybe_unused]] _sender
{
    m_WholePhraseTextSearch = !m_WholePhraseTextSearch;
    [self updateTextMenu];
    [self onSearchSettingsUIChanged:_sender];
}

- (void)onTextMenuNotContainingClicked:(id) [[maybe_unused]] _sender
{
    m_NotContainingTextSearch = !m_NotContainingTextSearch;
    [self updateTextMenu];
    [self onSearchSettingsUIChanged:_sender];
}

- (void)onMaskMenuHistoryEntryClicked:(id)_sender
{
    const auto item = nc::objc_cast<NSMenuItem>(_sender);
    if( !item )
        return;
    const auto tag = item.tag;
    if( tag < 0 || static_cast<size_t>(tag) >= m_MaskHistory.size() )
        return;
    const auto history_entry = m_MaskHistory[tag];
    m_RegexSearch = history_entry.type == nc::panel::FindFilesMask::RegEx;
    [self.maskSearchField setStringValue:[NSString stringWithUTF8StdString:history_entry.string]];

    [self updateMasksMenu];
    [self onSearchSettingsUIChanged:_sender];
}

- (void)onMaskMenuRegExOptionClicked:(id)_sender
{
    m_RegexSearch = !m_RegexSearch;
    [self updateMasksMenu];
    [self updateMaskSearchFieldPrompt];
    [self onSearchSettingsUIChanged:_sender];
}

- (void)updateMaskSearchFieldPrompt
{
    NSString *tt = @"";
    NSString *ps = @"";
    if( m_RegexSearch ) {
        tt = NSLocalizedString(@"Specify a regular expression to match filenames with. (^M)",
                               "Tooltip for a regex filename match");
        ps = NSLocalizedString(@"Regular expression", "Placeholder prompt for a regex");
    }
    else {
        tt = NSLocalizedString(@"Use \"*\" for multiple-character wildcard, \"?\" for single-character wildcard and "
                               @"\",\" to specify more than one mask. (^M)",
                               "Tooltip for mask filename match");
        ps = NSLocalizedString(@"Mask: *, or *.t?t, or *.txt,*.jpg", "Placeholder prompt for a filemask");
    }
    self.maskSearchField.toolTip = tt;
    self.maskSearchField.placeholderString = ps;
}

- (void)onMaskMenuClearRecentsClicked:(id) [[maybe_unused]] sender
{
    m_MaskHistory.clear();
    [self updateMasksMenu];
}

- (void)insertFindFilesMaskIntoHistory:(const FindFilesMask &)_mask
{
    // update the search history - remove the entry if it was already there
    if( auto it = std::ranges::find(m_MaskHistory, _mask); it != m_MaskHistory.end() )
        m_MaskHistory.erase(it);

    // ... and place it to the front
    m_MaskHistory.insert(m_MaskHistory.begin(), _mask);

    // cap the history size if it grew too long
    if( m_MaskHistory.size() > g_MaximumMaskHistoryElements )
        m_MaskHistory.resize(g_MaximumMaskHistoryElements);

    // re-rebuild the pop-up menu template
    [self updateMasksMenu];
}

- (BOOL)control:(NSControl *)_control textView:(NSTextView *) [[maybe_unused]] _text_view doCommandBySelector:(SEL)_sel
{
    const auto menu_offset = 6.;
    if( _control == self.maskSearchField && _sel == @selector(moveDown:) ) {
        // show the mask field's combo box when the Down key is pressed
        const auto menu = self.maskSearchField.searchMenuTemplate;
        const auto bounds = self.maskSearchField.bounds;
        [menu popUpMenuPositioningItem:nil
                            atLocation:NSMakePoint(NSMinX(bounds), NSMaxY(bounds) + menu_offset)
                                inView:self.maskSearchField];
        return true;
    }
    if( _control == self.textSearchField && _sel == @selector(moveDown:) ) {
        // show the test field's combo box when the Down key is pressed
        const auto menu = self.textSearchField.searchMenuTemplate;
        const auto bounds = self.textSearchField.bounds;
        [menu popUpMenuPositioningItem:nil
                            atLocation:NSMakePoint(NSMinX(bounds), NSMaxY(bounds) + menu_offset)
                                inView:self.textSearchField];
        return true;
    }
    if( _sel == @selector(cancelOperation:) &&
        (_control == self.maskSearchField || _control == self.textSearchField) ) {
        // Don't allow the search field to swallow the Esc button, instead route it to the Close button
        [self OnClose:self];
        return true;
    }
    return false;
}

@end
