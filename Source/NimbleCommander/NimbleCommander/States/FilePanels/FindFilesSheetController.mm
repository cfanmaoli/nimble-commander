// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "FindFilesSheetController.h"
#include <Base/DispatchGroup.h>
#include <Base/KeyCodes.h>
#include <Base/dispatch_cpp.h>
#include <Config/Json.h>
#include <CUI/OverlayScrollView.h>
#include <NimbleCommander/Bootstrap/Config.h>
#include <NimbleCommander/Core/VFSInstanceManager.h>
#include <NimbleCommander/Core/VFSInstancePromise.h>
#include <NimbleCommander/States/FilePanels/PanelAux.h>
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
#include <numeric>
#include <optional>
#include <pstld/pstld.h>

static const auto g_StateMaskHistory = "filePanel.findFilesSheet.maskHistory";
static const auto g_StateTextHistory = "filePanel.findFilesSheet.textHistory";
static const auto g_StateTextRegex = "filePanel.findFilesSheet.textRegex";
static const auto g_StateSkipBinary = "filePanel.findFilesSheet.skipBinary";
static const auto g_StateRespectGitignore = "filePanel.findFilesSheet.respectGitignore";
static const int g_MaximumSearchResults = 262144;

namespace {

struct ContentMatchMeta {
    uint64_t line = 0;
    uint64_t count = 0;
    bool count_capped = false;
    std::string snippet;
    size_t snippet_offset = 0;
    size_t snippet_len = 0;
};

// Converts a UTF-8 byte range inside `_utf8` to a UTF-16 NSRange suitable for NSAttributedString.
NSRange Utf8ByteRangeToNSRange(const std::string &_utf8, size_t _byte_offset, size_t _byte_len)
{
    const size_t clamped_start = std::min(_byte_offset, _utf8.size());
    const size_t clamped_end = std::min(clamped_start + _byte_len, _utf8.size());
    NSString *const prefix = [[NSString alloc] initWithBytes:_utf8.data()
                                                      length:clamped_start
                                                    encoding:NSUTF8StringEncoding];
    NSString *const matched = [[NSString alloc] initWithBytes:_utf8.data() + clamped_start
                                                       length:clamped_end - clamped_start
                                                     encoding:NSUTF8StringEncoding];
    if( prefix == nil || matched == nil )
        return NSMakeRange(NSNotFound, 0);
    return NSMakeRange(prefix.length, matched.length);
}

} // namespace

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
        if( arr.GetType() == nc::config::kArrayType )
            for( auto i = arr.Begin(), e = arr.End(); i != e; ++i )
                if( i->GetType() == nc::config::kStringType )
                    emplace_back(i->GetString());
    }

    ~FindFilesSheetComboHistory()
    {
        nc::config::Value arr(nc::config::kArrayType);
        for( const auto &s : *this )
            arr.PushBack(nc::config::Value(s));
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

struct FindFilesSearchState {
    std::atomic_uint64_t search_generation{0};
    std::atomic<size_t> queued_results_count{0};

    std::mutex engine_mutex;
    std::shared_ptr<SearchForFiles> file_search;
    std::shared_ptr<nc::core::ParallelFileSearch> parallel_file_search;
    std::shared_ptr<nc::core::ParallelContentSearch> parallel_content_search;

    std::mutex batch_mutex;
    std::vector<FindFilesSheetControllerFoundItem> pending_batch;
    uint64_t pending_batch_generation = 0;

    std::mutex looking_in_mutex;
    std::string looking_in_path;

    std::mutex vfs_mgr_mutex;
    nc::core::VFSInstanceManager *vfs_instance_manager = nullptr;

    nc::base::DispatchGroup stat_group; // for native VFS
    nc::base::SerialQueue stat_queue;   // for custom VFS

    bool IsRunning()
    {
        const std::lock_guard lock{engine_mutex};
        if( parallel_file_search && parallel_file_search->IsRunning() )
            return true;
        if( parallel_content_search && parallel_content_search->IsRunning() )
            return true;
        return file_search && file_search->IsRunning();
    }

    void StopEngines()
    {
        const std::lock_guard lock{engine_mutex};
        if( parallel_file_search )
            parallel_file_search->Stop();
        if( parallel_content_search )
            parallel_content_search->Stop();
        if( file_search )
            file_search->Stop();
    }

    void DetachAndStopEngines(bool _replace_file_search)
    {
        std::shared_ptr<nc::core::ParallelFileSearch> pf;
        std::shared_ptr<nc::core::ParallelContentSearch> pc;
        std::shared_ptr<SearchForFiles> fs;
        {
            const std::lock_guard lock{engine_mutex};
            pf = std::move(parallel_file_search);
            pc = std::move(parallel_content_search);
            if( _replace_file_search ) {
                fs = std::move(file_search);
                file_search = std::make_shared<SearchForFiles>();
            }
            else if( file_search ) {
                fs = std::move(file_search);
            }
        }
        if( pf )
            pf->Stop();
        if( pc )
            pc->Stop();
        if( fs )
            fs->Stop();
        if( pf || pc || fs ) {
            dispatch_to_background([pf, pc, fs] {
                if( pf )
                    pf->Wait();
                if( pc )
                    pc->Wait();
                if( fs )
                    fs->Wait();
            });
        }
    }
};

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
@property(nonatomic) NSPopUpButton *SizeRelationPopUp;
@property(nonatomic) NSTextField *SizeTextField;
@property(nonatomic) NSString *SizeTextFieldValue;
@property(nonatomic) NSPopUpButton *SizeMetricPopUp;
@property(nonatomic) NSButton *SearchInSubDirsButton;
@property(nonatomic) NSButton *SearchInArchivesButton;
@property(nonatomic) NSButton *TextRegexButton;
@property(nonatomic) NSButton *SkipBinaryButton;
@property(nonatomic) NSButton *RespectGitignoreButton;
@property(nonatomic) NSPopUpButton *searchForPopup;
@property(nonatomic) NSTextField *itemsFoundLabel;
@property(nonatomic) NSTextField *itemsFoundCountLabel;
@property(nonatomic) NSProgressIndicator *progressIndicator;
@property(nonatomic) NSTextField *invalidMaskWarningLabel;
@property(nonatomic) NSTextField *invalidTextRegexWarningLabel;
@property(nonatomic) NSBox *matchPreviewBox;
@property(nonatomic) NSTextField *matchPreviewField;
@property(nonatomic) bool focusedItemIsReg;
@property(nonatomic) bool filenameMaskIsOk;
@property(nonatomic) bool textRegexIsOk;

@end

@interface NCFindFilesSheetWindow : NCSheetWithHotkeys
@end

@implementation NCFindFilesSheetWindow

- (void)cancelOperation:(id)_sender
{
    if( auto *const ctrl = nc::objc_cast<FindFilesSheetController>(self.windowController) ) {
        [ctrl cancelOperation:_sender];
        return;
    }
    [super cancelOperation:_sender];
}

- (BOOL)performKeyEquivalent:(NSEvent *)_event
{
    if( [super performKeyEquivalent:_event] )
        return YES;

    constexpr NSEventModifierFlags kRelevantModifiers =
        NSEventModifierFlagCommand | NSEventModifierFlagOption | NSEventModifierFlagShift | NSEventModifierFlagControl;
    if( _event.type == NSEventTypeKeyDown &&
        (_event.modifierFlags & kRelevantModifiers) == NSEventModifierFlagCommand &&
        ([_event.charactersIgnoringModifiers isEqualToString:@"."] || [_event.characters isEqualToString:@"."]) ) {
        NSResponder *const fr = self.firstResponder;
        if( [fr conformsToProtocol:@protocol(NSTextInputClient)] &&
            [static_cast<id<NSTextInputClient>>(fr) hasMarkedText] ) {
            return NO;
        }
        if( auto *const tv = nc::objc_cast<NSTextView>(fr) ) {
            [tv doCommandBySelector:@selector(cancelOperation:)];
            return YES;
        }
        [self cancelOperation:nil];
        return YES;
    }
    return NO;
}

- (void)keyDown:(NSEvent *)_event
{
    constexpr NSEventModifierFlags kRelevantModifiers =
        NSEventModifierFlagCommand | NSEventModifierFlagOption | NSEventModifierFlagShift | NSEventModifierFlagControl;
    if( _event.type == NSEventTypeKeyDown && _event.keyCode == nc::base::keycodes::kVK_Escape &&
        (_event.modifierFlags & kRelevantModifiers) == 0 ) {
        [self cancelOperation:nil];
        return;
    }
    [super keyDown:_event];
}

@end

@implementation FindFilesSheetController {
    std::shared_ptr<VFSHost> m_Host;
    std::string m_Path;
    std::shared_ptr<FindFilesSearchState> m_SearchState;
    std::atomic_uint64_t m_SortGeneration;
    void (^m_PendingSortCompletion)();
    uint64_t m_PendingSortCompletionGen;

    bool m_UIChanged;
    bool m_DidAnySearchStarted;
    bool m_SearchingNow;
    bool m_FocusedItemIsReg;
    bool m_FilenameMaskIsOk;
    bool m_TextRegexIsOk;
    bool m_LastSearchHadContent;
    NSString *m_TextRegexError;
    NSLayoutConstraint *m_MatchPreviewHeightConstraint;
    NSLayoutConstraint *m_MatchPreviewTopConstraint;
    std::optional<FindFilesSheetControllerFoundItem> m_FocusedItem;
    std::vector<FindFilesSheetControllerFoundItem> m_FoundItems;
    std::vector<size_t> m_SortedIndices;
    std::vector<std::pair<std::string, bool>> m_SortSpec;
    FindFilesSheetSizeToStringTransformer *m_SizeTransformer;
    FindFilesSheetTimeToStringTransformer *m_TimeTransformer;

    bool m_RegexSearch;
    bool m_RegexTextSearch;
    bool m_SkipBinaryContentSearch;
    bool m_RespectGitignore;
    bool m_CaseSensitiveTextSearch;
    bool m_WholePhraseTextSearch;
    bool m_NotContainingTextSearch;
    nc::utility::Encoding m_TextSearchEncoding;

    std::vector<nc::panel::FindFilesMask> m_MaskHistory;
    std::unique_ptr<FindFilesSheetComboHistory> m_TextHistory;

    NSTimer *m_BatchDrainTimer;
    NSTimer *m_LookingInPathUpdateTimer;

    std::optional<FindFilesSheetControllerFoundItem> m_DoubleClickedItem;
    std::function<void(const std::vector<nc::vfs::VFSPath> &_filepaths)> m_OnPanelize;
    std::function<void(const nc::panel::FindFilesSheetViewRequest &)> m_OnView;
}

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
@synthesize SizeRelationPopUp;
@synthesize SizeTextField;
@synthesize SizeTextFieldValue;
@synthesize SizeMetricPopUp;
@synthesize SearchInSubDirsButton;
@synthesize SearchInArchivesButton;
@synthesize TextRegexButton;
@synthesize SkipBinaryButton;
@synthesize RespectGitignoreButton;
@synthesize searchForPopup;
@synthesize itemsFoundLabel;
@synthesize itemsFoundCountLabel;
@synthesize progressIndicator;
@synthesize invalidMaskWarningLabel;
@synthesize invalidTextRegexWarningLabel;
@synthesize matchPreviewBox;
@synthesize matchPreviewField;
@synthesize focusedItemIsReg = m_FocusedItemIsReg;
@synthesize filenameMaskIsOk = m_FilenameMaskIsOk;
@synthesize textRegexIsOk = m_TextRegexIsOk;

- (instancetype)init
{
    self = [super init];
    if( self ) {
        m_SearchState = std::make_shared<FindFilesSearchState>();
        m_SearchState->file_search = std::make_shared<SearchForFiles>();
        m_SortGeneration.store(0, std::memory_order_relaxed);
        m_PendingSortCompletion = nil;
        m_PendingSortCompletionGen = 0;
        m_SortSpec = {{"location", true}, {"filename", true}, {"size", true}, {"mdate", true}};
        m_SizeTransformer = [[FindFilesSheetSizeToStringTransformer alloc] init];
        m_TimeTransformer = [[FindFilesSheetTimeToStringTransformer alloc] init];
        m_RegexSearch = false;
        m_RegexTextSearch = StateConfig().Has(g_StateTextRegex) ? StateConfig().GetBool(g_StateTextRegex) : false;
        m_SkipBinaryContentSearch =
            StateConfig().Has(g_StateSkipBinary) ? StateConfig().GetBool(g_StateSkipBinary) : true;
        m_RespectGitignore =
            StateConfig().Has(g_StateRespectGitignore) ? StateConfig().GetBool(g_StateRespectGitignore) : false;
        m_CaseSensitiveTextSearch = false;
        m_WholePhraseTextSearch = false;
        m_NotContainingTextSearch = false;
        m_TextSearchEncoding = nc::utility::Encoding::ENCODING_UTF8;
        m_MaskHistory = nc::panel::LoadFindFilesMasks(StateConfig(), g_StateMaskHistory);
        m_TextHistory = std::make_unique<FindFilesSheetComboHistory>(16, g_StateTextHistory);
        m_UIChanged = true;
        m_FocusedItem.reset();
        m_FocusedItemIsReg = false;
        m_DidAnySearchStarted = false;
        m_SearchingNow = false;
        m_FilenameMaskIsOk = true;
        m_TextRegexIsOk = true;
        m_LastSearchHadContent = false;
        m_TextRegexError = nil;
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

- (void)setTextRegexIsOk:(bool)_ok
{
    m_TextRegexIsOk = _ok;
    if( self.isWindowLoaded )
        [self syncUIState];
}

- (void)updateMatchPreviewBar
{
    if( !self.isWindowLoaded || self.matchPreviewBox == nil )
        return;

    const bool show = m_LastSearchHadContent && m_FocusedItem.has_value() && !m_FocusedItem->match_snippet.empty();
    self.matchPreviewBox.hidden = !show;
    m_MatchPreviewHeightConstraint.constant = show ? 26. : 0.;
    m_MatchPreviewTopConstraint.constant = show ? 6. : 0.;

    if( !show ) {
        self.matchPreviewField.attributedStringValue = [[NSAttributedString alloc] initWithString:@""];
        self.matchPreviewField.toolTip = nil;
        return;
    }

    const auto &data = *m_FocusedItem;
    NSString *const count_str =
        data.match_count_capped
            ? [NSString stringWithFormat:@"%llu+", static_cast<unsigned long long>(data.match_count)]
            : [NSString stringWithFormat:@"%llu", static_cast<unsigned long long>(data.match_count)];
    NSString *const prefix_fmt =
        (data.match_count == 1 && !data.match_count_capped)
            ? NSLocalizedString(@"Line %llu · %@ match: ", "Find files content preview prefix (singular)")
            : NSLocalizedString(@"Line %llu · %@ matches: ", "Find files content preview prefix (plural)");
    NSString *const prefix_str =
        [NSString stringWithFormat:prefix_fmt, static_cast<unsigned long long>(data.match_line), count_str];
    NSString *const snippet_str = [NSString stringWithUTF8StdString:data.match_snippet];

    NSFont *const prefix_font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize weight:NSFontWeightMedium];
    NSFont *const mono_font = [NSFont monospacedSystemFontOfSize:NSFont.smallSystemFontSize weight:NSFontWeightRegular];
    NSFont *const mono_bold = [NSFont monospacedSystemFontOfSize:NSFont.smallSystemFontSize
                                                          weight:NSFontWeightSemibold];

    NSMutableAttributedString *const attr = [[NSMutableAttributedString alloc] init];
    [attr appendAttributedString:[[NSAttributedString alloc]
                                     initWithString:prefix_str
                                         attributes:@{
                                             NSFontAttributeName: prefix_font,
                                             NSForegroundColorAttributeName: NSColor.secondaryLabelColor,
                                         }]];
    const NSUInteger snippet_base = attr.length;
    [attr appendAttributedString:[[NSAttributedString alloc] initWithString:snippet_str
                                                                 attributes:@{
                                                                     NSFontAttributeName: mono_font,
                                                                     NSForegroundColorAttributeName: NSColor.labelColor,
                                                                 }]];

    if( data.match_snippet_len > 0 ) {
        const NSRange rel =
            Utf8ByteRangeToNSRange(data.match_snippet, data.match_snippet_offset, data.match_snippet_len);
        if( rel.location != NSNotFound && rel.length > 0 && snippet_base + rel.location + rel.length <= attr.length ) {
            const NSRange full_range = NSMakeRange(snippet_base + rel.location, rel.length);
            [attr addAttributes:@{
                NSFontAttributeName: mono_bold,
                NSBackgroundColorAttributeName: [NSColor.findHighlightColor colorWithAlphaComponent:0.42],
                NSForegroundColorAttributeName: NSColor.labelColor,
            }
                          range:full_range];
        }
    }

    self.matchPreviewField.attributedStringValue = attr;
    self.matchPreviewField.toolTip = [NSString stringWithFormat:@"%@%@", prefix_str, snippet_str];
}

- (void)syncUIState
{
    const bool searching = m_SearchingNow;
    const size_t count = m_SortedIndices.size();

    self.SearchButton.title = searching ? NSLocalizedString(@"Stop", "Find files stop button title")
                                        : NSLocalizedString(@"Search", "Find files search button title");
    self.SearchButton.enabled = searching || m_TextRegexIsOk;
    if( searching )
        [self.progressIndicator startAnimation:nil];
    else
        [self.progressIndicator stopAnimation:nil];

    self.itemsFoundLabel.hidden = !m_DidAnySearchStarted;
    self.itemsFoundCountLabel.hidden = !m_DidAnySearchStarted;
    self.itemsFoundCountLabel.stringValue = [NSString stringWithFormat:@"%zu", count];

    self.ViewButton.enabled = m_FocusedItem.has_value() && m_FocusedItemIsReg;
    self.GoToButton.enabled = m_FocusedItem.has_value();
    self.PanelButton.enabled = (count > 0) && !searching;
    self.invalidMaskWarningLabel.hidden = m_FilenameMaskIsOk;
    self.invalidTextRegexWarningLabel.hidden = m_TextRegexIsOk;
    self.invalidTextRegexWarningLabel.toolTip =
        m_TextRegexError ?: NSLocalizedString(@"The regular expression is invalid", "Find files invalid regex tooltip");

    self.SearchInSubDirsButton.enabled = !searching;
    self.SearchInArchivesButton.enabled = !searching;
    self.TextRegexButton.enabled = !searching;
    self.SkipBinaryButton.enabled = !searching;
    self.RespectGitignoreButton.enabled = !searching;
    self.searchForPopup.enabled = !searching;
    self.maskSearchField.enabled = !searching;
    self.textSearchField.enabled = !searching;
    self.SizeRelationPopUp.enabled = !searching;
    self.SizeTextField.enabled = !searching;
    self.SizeMetricPopUp.enabled = !searching;

    [self updateMatchPreviewBar];
}

- (void)loadWindow
{
    const auto style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
                       NSWindowStyleMaskResizable;
    NCFindFilesSheetWindow *const win =
        [[NCFindFilesSheetWindow alloc] initWithContentRect:NSMakeRect(0., 0., 622., 696.)
                                                  styleMask:style
                                                    backing:NSBackingStoreBuffered
                                                      defer:true];
    win.minSize = NSMakeSize(480., 400.);
    win.releasedWhenClosed = false;
    win.allowsToolTipsWhenApplicationIsInactive = false;
    win.autorecalculatesKeyViewLoop = false;
    win.frameAutosaveName = @"FindFilesSheet";

    NSView *const content = win.contentView;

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

    NSTextField *const text_warn_lbl = [NSTextField labelWithString:@"\u26A0\uFE0F"];
    text_warn_lbl.translatesAutoresizingMaskIntoConstraints = false;
    text_warn_lbl.toolTip = NSLocalizedString(@"The regular expression is invalid", "Find files invalid regex tooltip");
    text_warn_lbl.hidden = true;
    [content addSubview:text_warn_lbl];
    self.invalidTextRegexWarningLabel = text_warn_lbl;

    NSButton *const text_regex_cb =
        [NSButton checkboxWithTitle:NSLocalizedString(@"Regular expression", "Find files content regex checkbox")
                             target:self
                             action:@selector(onTextRegexCheckboxClicked:)];
    text_regex_cb.translatesAutoresizingMaskIntoConstraints = false;
    text_regex_cb.controlSize = NSControlSizeSmall;
    text_regex_cb.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    text_regex_cb.state = m_RegexTextSearch ? NSControlStateValueOn : NSControlStateValueOff;
    [content addSubview:text_regex_cb];
    self.TextRegexButton = text_regex_cb;

    NSButton *const skip_binary_cb =
        [NSButton checkboxWithTitle:NSLocalizedString(@"Skip binary files", "Find files skip binary checkbox")
                             target:self
                             action:@selector(onSkipBinaryCheckboxClicked:)];
    skip_binary_cb.translatesAutoresizingMaskIntoConstraints = false;
    skip_binary_cb.controlSize = NSControlSizeSmall;
    skip_binary_cb.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    skip_binary_cb.state = m_SkipBinaryContentSearch ? NSControlStateValueOn : NSControlStateValueOff;
    [content addSubview:skip_binary_cb];
    self.SkipBinaryButton = skip_binary_cb;

    NSButton *const gitignore_cb =
        [NSButton checkboxWithTitle:NSLocalizedString(@"Respect .gitignore", "Find files respect gitignore checkbox")
                             target:self
                             action:@selector(onRespectGitignoreCheckboxClicked:)];
    gitignore_cb.translatesAutoresizingMaskIntoConstraints = false;
    gitignore_cb.controlSize = NSControlSizeSmall;
    gitignore_cb.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    gitignore_cb.state = m_RespectGitignore ? NSControlStateValueOn : NSControlStateValueOff;
    [content addSubview:gitignore_cb];
    self.RespectGitignoreButton = gitignore_cb;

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
    NSScrollView *const scroll_view = [[NCOverlayScrollView alloc] initWithFrame:NSZeroRect];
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

    NSBox *const preview_box = [[NSBox alloc] initWithFrame:NSZeroRect];
    preview_box.translatesAutoresizingMaskIntoConstraints = false;
    preview_box.boxType = NSBoxCustom;
    preview_box.titlePosition = NSNoTitle;
    preview_box.cornerRadius = 5.;
    preview_box.borderWidth = 1.;
    preview_box.borderColor = NSColor.separatorColor;
    preview_box.fillColor = NSColor.controlBackgroundColor;
    preview_box.contentViewMargins = NSMakeSize(8., 3.);
    preview_box.hidden = true;
    [content addSubview:preview_box];
    self.matchPreviewBox = preview_box;

    NSTextField *const preview_field = [NSTextField labelWithString:@""];
    preview_field.translatesAutoresizingMaskIntoConstraints = false;
    preview_field.lineBreakMode = NSLineBreakByTruncatingTail;
    preview_field.usesSingleLineMode = true;
    preview_field.selectable = true;
    [preview_field setContentCompressionResistancePriority:100. forOrientation:NSLayoutConstraintOrientationHorizontal];
    [preview_box.contentView addSubview:preview_field];
    [NSLayoutConstraint activateConstraints:@[
        [preview_field.leadingAnchor constraintEqualToAnchor:preview_box.contentView.leadingAnchor],
        [preview_field.trailingAnchor constraintEqualToAnchor:preview_box.contentView.trailingAnchor],
        [preview_field.centerYAnchor constraintEqualToAnchor:preview_box.contentView.centerYAnchor],
    ]];
    self.matchPreviewField = preview_field;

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
    NSButton *const close_btn = make_btn(NSLocalizedString(@"Close", ""), @selector(OnClose:), @"\u238B", nil);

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
    text_sf.nextKeyView = text_regex_cb;
    text_regex_cb.nextKeyView = skip_binary_cb;
    skip_binary_cb.nextKeyView = gitignore_cb;
    gitignore_cb.nextKeyView = size_rel;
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

        [text_warn_lbl.leadingAnchor constraintEqualToAnchor:text_sf.trailingAnchor constant:8.],
        [text_warn_lbl.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],
        [text_warn_lbl.firstBaselineAnchor constraintEqualToAnchor:text_sf.firstBaselineAnchor],

        [text_regex_cb.topAnchor constraintEqualToAnchor:text_sf.bottomAnchor constant:4.],
        [text_regex_cb.leadingAnchor constraintEqualToAnchor:text_sf.leadingAnchor constant:6.],

        [skip_binary_cb.firstBaselineAnchor constraintEqualToAnchor:text_regex_cb.firstBaselineAnchor],
        [skip_binary_cb.leadingAnchor constraintEqualToAnchor:text_regex_cb.trailingAnchor constant:12.],
        [skip_binary_cb.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],

        [gitignore_cb.topAnchor constraintEqualToAnchor:text_regex_cb.bottomAnchor constant:3.],
        [gitignore_cb.leadingAnchor constraintEqualToAnchor:text_regex_cb.leadingAnchor],
        [gitignore_cb.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],

        [size_rel.topAnchor constraintEqualToAnchor:gitignore_cb.bottomAnchor constant:6.],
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

        [scroll_view.topAnchor constraintEqualToAnchor:size_rel.bottomAnchor constant:12.],
        [scroll_view.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [scroll_view.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [scroll_view.widthAnchor constraintGreaterThanOrEqualToConstant:100.],
        [scroll_view.heightAnchor constraintGreaterThanOrEqualToConstant:100.],

        [preview_box.leadingAnchor constraintEqualToAnchor:scroll_view.leadingAnchor],
        [preview_box.trailingAnchor constraintEqualToAnchor:scroll_view.trailingAnchor],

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

        [search_btn.topAnchor constraintEqualToAnchor:preview_box.bottomAnchor constant:20.],
        [search_btn.leadingAnchor constraintEqualToAnchor:goto_btn.trailingAnchor constant:12.],
        [search_btn.firstBaselineAnchor constraintEqualToAnchor:close_btn.firstBaselineAnchor],
        [search_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],

        [close_btn.leadingAnchor constraintEqualToAnchor:search_btn.trailingAnchor constant:12.],
        [close_btn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [close_btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20.],
        [close_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],
    ]];

    m_MatchPreviewTopConstraint = [preview_box.topAnchor constraintEqualToAnchor:scroll_view.bottomAnchor constant:0.];
    m_MatchPreviewHeightConstraint = [preview_box.heightAnchor constraintEqualToConstant:0.];
    m_MatchPreviewTopConstraint.active = true;
    m_MatchPreviewHeightConstraint.active = true;

    win.initialFirstResponder = mask_sf;
    self.window = win;
}

- (void)dealloc
{
    m_SearchState->search_generation.fetch_add(1, std::memory_order_acq_rel);
    {
        const std::lock_guard lock{m_SearchState->vfs_mgr_mutex};
        m_SearchState->vfs_instance_manager = nullptr;
    }
    m_SearchState->DetachAndStopEngines(false);
    nc::panel::StoreFindFilesMasks(StateConfig(), g_StateMaskHistory, m_MaskHistory);
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)windowDidLoad
{
    [super windowDidLoad];

    self.TableView.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
    [self.TableView sizeToFit];

    self.TableView.sortDescriptors = @[
        [NSSortDescriptor sortDescriptorWithKey:@"location" ascending:YES],
        [NSSortDescriptor sortDescriptorWithKey:@"filename" ascending:YES],
        [NSSortDescriptor sortDescriptorWithKey:@"size" ascending:YES],
        [NSSortDescriptor sortDescriptorWithKey:@"mdate" ascending:YES]
    ];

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

static uint64_t FoundItemSortSize(const FindFilesSheetControllerFoundItem &_item) noexcept
{
    return _item.st.mode_bits.dir ? std::numeric_limits<uint64_t>::max() : _item.st.size;
}

static int CompareFoundItems(const FindFilesSheetControllerFoundItem &_a,
                             const FindFilesSheetControllerFoundItem &_b,
                             const std::vector<std::pair<std::string, bool>> &_sort_spec) noexcept
{
    for( const auto &[key, ascending] : _sort_spec ) {
        int c = 0;
        if( key == "location" )
            c = _a.rel_path.compare(_b.rel_path);
        else if( key == "filename" )
            c = _a.filename.compare(_b.filename);
        else if( key == "size" ) {
            const uint64_t sa = FoundItemSortSize(_a);
            const uint64_t sb = FoundItemSortSize(_b);
            if( sa < sb )
                c = -1;
            else if( sa > sb )
                c = 1;
        }
        else if( key == "mdate" ) {
            const auto ta = _a.st.mtime.tv_sec;
            const auto tb = _b.st.mtime.tv_sec;
            if( ta < tb )
                c = -1;
            else if( ta > tb )
                c = 1;
        }
        if( c != 0 )
            return ascending ? c : -c;
    }
    return 0;
}

- (void)sortResultsWithCompletion:(void (^)())_completion
{
    const size_t n = m_FoundItems.size();
    const uint64_t sort_gen = m_SortGeneration.fetch_add(1, std::memory_order_acq_rel) + 1;
    const auto spec = m_SortSpec;
    if( n <= 2000 ) {
        void (^completion)() = m_PendingSortCompletion;
        if( _completion != nil )
            completion = [_completion copy];
        m_PendingSortCompletion = nil;
        m_PendingSortCompletionGen = 0;
        std::vector<size_t> indices(n);
        std::ranges::iota(indices, size_t{0});
        std::ranges::sort(indices, [&](size_t _ai, size_t _bi) {
            return CompareFoundItems(m_FoundItems[_ai], m_FoundItems[_bi], spec) < 0;
        });
        m_SortedIndices = std::move(indices);
        [self.TableView reloadData];
        [self refreshFocusedItemFromSelection];
        if( completion != nil )
            completion();
        return;
    }

    // Keep existing m_SortedIndices intact while sorting in the background so the table stays
    // populated and Panelize/GoTo/View remain valid; store completion on main thread so the
    // background block never retains self.
    if( _completion != nil ) {
        m_PendingSortCompletion = [_completion copy];
        m_PendingSortCompletionGen = sort_gen;
    }
    else if( m_PendingSortCompletion != nil ) {
        m_PendingSortCompletionGen = sort_gen;
    }
    auto items_ptr = std::make_shared<std::vector<FindFilesSheetControllerFoundItem>>(m_FoundItems);
    auto indices = std::vector<size_t>(n);
    std::ranges::iota(indices, size_t{0});
    __weak FindFilesSheetController *const weak_self = self;
    dispatch_to_background(
        [weak_self, sort_gen, spec, items_ptr = std::move(items_ptr), indices = std::move(indices)]() mutable {
            pstld::sort(indices.begin(), indices.end(), [&](size_t _ai, size_t _bi) {
                return CompareFoundItems((*items_ptr)[_ai], (*items_ptr)[_bi], spec) < 0;
            });
            dispatch_to_main_queue([weak_self, sort_gen, indices = std::move(indices)]() mutable {
                FindFilesSheetController *const me = weak_self;
                if( me == nil || me->m_SortGeneration.load(std::memory_order_acquire) != sort_gen )
                    return;
                // Preserve any live results drained while the background sort was executing.
                const size_t current_count = me->m_FoundItems.size();
                const size_t sorted_count = indices.size();
                if( current_count > sorted_count ) {
                    indices.reserve(current_count);
                    for( size_t i = sorted_count; i < current_count; ++i )
                        indices.push_back(i);
                }
                me->m_SortedIndices = std::move(indices);
                void (^completion)() = nil;
                if( me->m_PendingSortCompletionGen == sort_gen ) {
                    completion = me->m_PendingSortCompletion;
                    me->m_PendingSortCompletion = nil;
                    me->m_PendingSortCompletionGen = 0;
                }
                [me.TableView reloadData];
                [me refreshFocusedItemFromSelection];
                if( completion != nil )
                    completion();
            });
        });
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *) [[maybe_unused]] _table_view
{
    return static_cast<NSInteger>(m_SortedIndices.size());
}

- (id)tableView:(NSTableView *) [[maybe_unused]] _table_view
    objectValueForTableColumn:(NSTableColumn *)_table_column
                          row:(NSInteger)_row
{
    if( _row < 0 || static_cast<size_t>(_row) >= m_SortedIndices.size() )
        return nil;
    const size_t idx = m_SortedIndices[static_cast<size_t>(_row)];
    if( idx >= m_FoundItems.size() )
        return nil;
    const auto &item = m_FoundItems[idx];
    NSString *const ident = _table_column.identifier;
    if( [ident isEqualToString:@"location"] )
        return [NSString stringWithUTF8StdString:item.rel_path];
    if( [ident isEqualToString:@"filename"] )
        return [NSString stringWithUTF8StdString:item.filename];
    if( [ident isEqualToString:@"size"] )
        return [m_SizeTransformer transformedValue:@(FoundItemSortSize(item))];
    if( [ident isEqualToString:@"mdate"] )
        return [m_TimeTransformer transformedValue:@(static_cast<uint64_t>(item.st.mtime.tv_sec))];
    return nil;
}

- (void)tableView:(NSTableView *)_table_view
    sortDescriptorsDidChange:(NSArray<NSSortDescriptor *> *) [[maybe_unused]] _old_descriptors
{
    m_SortSpec.clear();
    for( NSSortDescriptor *sd in _table_view.sortDescriptors ) {
        if( sd.key != nil )
            m_SortSpec.emplace_back(sd.key.UTF8String, sd.ascending);
    }
    [self sortResultsWithCompletion:nil];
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

- (void)cancelOperation:(id)_sender
{
    if( m_SearchingNow || [self searchIsRunning] ) {
        [self stopSearch];
        return;
    }
    [self OnClose:_sender];
}

- (IBAction)OnClose:(id) [[maybe_unused]] _sender
{
    m_SearchState->search_generation.fetch_add(1, std::memory_order_acq_rel);
    m_SortGeneration.fetch_add(1, std::memory_order_acq_rel);
    m_PendingSortCompletion = nil;
    m_PendingSortCompletionGen = 0;
    {
        const std::lock_guard lock{m_SearchState->vfs_mgr_mutex};
        m_SearchState->vfs_instance_manager = nullptr;
    }
    [m_BatchDrainTimer invalidate];
    m_BatchDrainTimer = nil;
    [m_LookingInPathUpdateTimer invalidate];
    m_LookingInPathUpdateTimer = nil;
    [self detachAndStopSearchEnginesReplaceFileSearch:false];
    self.searchingNow = false;
    m_OnPanelize = nullptr;
    [self endSheet:NSModalResponseOK];
}

- (bool)searchIsRunning
{
    return m_SearchState->IsRunning();
}

- (void)stopSearch
{
    dispatch_assert_main_queue();
    const uint64_t current_gen = m_SearchState->search_generation.load(std::memory_order_acquire);
    [self drainBatchForGeneration:current_gen reload:false];
    m_SearchState->search_generation.fetch_add(1, std::memory_order_acq_rel);
    m_SortGeneration.fetch_add(1, std::memory_order_acq_rel);
    m_PendingSortCompletion = nil;
    m_PendingSortCompletionGen = 0;
    [m_BatchDrainTimer invalidate];
    m_BatchDrainTimer = nil;
    [m_LookingInPathUpdateTimer invalidate];
    m_LookingInPathUpdateTimer = nil;
    self.LookingIn.stringValue = @"";
    [self detachAndStopSearchEnginesReplaceFileSearch:true];
    self.searchingNow = false;
    [self syncUIState];
    [self.TableView reloadData];
    if( !m_SortedIndices.empty() && self.TableView.selectedRow < 0 ) {
        [self.TableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:false];
    }
    [self refreshFocusedItemFromSelection];
    [self setupReturnKey];
}

- (void)detachAndStopSearchEnginesReplaceFileSearch:(bool)_replace_file_search
{
    m_SearchState->DetachAndStopEngines(_replace_file_search);
}

+ (void)finishSearchState:(const std::shared_ptr<FindFilesSearchState> &)_state
               generation:(uint64_t)_generation
               controller:(__weak FindFilesSheetController *)_weak_self
{
    dispatch_assert_background_queue();
    _state->stat_group.Wait();
    _state->stat_queue.Wait();

    dispatch_to_main_queue([_state, _weak_self, _generation] {
        FindFilesSheetController *const me = _weak_self;
        if( me == nil || _state->search_generation.load(std::memory_order_acquire) != _generation )
            return;
        [me->m_BatchDrainTimer invalidate];
        me->m_BatchDrainTimer = nil;
        [me->m_LookingInPathUpdateTimer invalidate];
        me->m_LookingInPathUpdateTimer = nil;
        me.LookingIn.stringValue = @"";

        [me drainBatchForGeneration:_generation reload:false];
        // Keep searchingNow true until sorting completes so Panelize/GoTo/View see final order.
        [me sortResultsWithCompletion:^{
          FindFilesSheetController *const strong_me = _weak_self;
          if( strong_me == nil || _state->search_generation.load(std::memory_order_acquire) != _generation )
              return;
          strong_me.searchingNow = false;
          [strong_me syncUIState];
          if( !strong_me->m_SortedIndices.empty() ) {
              [strong_me.window makeFirstResponder:strong_me.TableView];
              [strong_me.TableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:false];
          }
          [strong_me refreshFocusedItemFromSelection];
          [strong_me setupReturnKey];
        }];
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

// The parallel engines cover the native filesystem without archives.
// ParallelContentSearch (backed by ripgrep core crates) handles UTF-8 literal & regex queries,
// Unicode case-folding/whole-word, size limits, not-containing, binary skipping, and .gitignore.
- (bool)canUseParallelSearchWithContent:(bool)_has_content
{
    if( !m_Host || !m_Host->IsNativeFS() )
        return false;
    const int options = [self searchOptionsFromUI];
    if( (options & SearchForFiles::Options::LookInArchives) != 0 )
        return false;
    if( _has_content ) {
        if( m_TextSearchEncoding != nc::utility::Encoding::ENCODING_UTF8 )
            return false;
        // Content regex is only supported by the ripgrep engine; honor it even if parallelSearch is off.
        if( !m_RegexTextSearch && !GlobalConfig().GetBool("filePanel.general.parallelSearch") )
            return false;
    }
    else if( !GlobalConfig().GetBool("filePanel.general.parallelSearch") ) {
        return false;
    }
    return true;
}

- (bool)startParallelSearchWithMask:(const std::string &)_mask
                           maskType:(nc::utility::FileMask::Type)_mask_type
                         hasContent:(bool)_has_content
                             option:(int)_options
                         foundBlock:(const std::function<void(std::string_view,
                                                              const char *,
                                                              VFSHost &,
                                                              CFRange,
                                                              const VFSStat *,
                                                              const ContentMatchMeta *)> &)_found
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
        filter.is_regex = m_RegexTextSearch;
        filter.case_sensitive = m_CaseSensitiveTextSearch;
        filter.whole_phrase = m_WholePhraseTextSearch;
        filter.not_containing = m_NotContainingTextSearch;
        filter.respect_gitignore = m_RespectGitignore;
        filter.skip_binary = m_SkipBinaryContentSearch;
        filter.go_into_subdirs = go_into_subdirs;
        const SearchForFiles::FilterSize size = [self searchFilterSizeFromUI];
        if( size.min != 0 ) {
            filter.enforce_min_file_size = true;
            filter.min_file_size = size.min;
        }
        if( size.max != std::numeric_limits<uint64_t>::max() ) {
            filter.enforce_max_file_size = true;
            filter.max_file_size = size.max;
        }

        auto engine = std::make_shared<nc::core::ParallelContentSearch>();
        {
            const std::lock_guard lock{m_SearchState->engine_mutex};
            m_SearchState->parallel_content_search = engine;
        }
        const auto found = [host, _found](const nc::core::ParallelContentSearch::Hit &_hit) {
            const CFRange content_pos = (_hit.match_count > 0) ? CFRangeMake(static_cast<CFIndex>(_hit.offset),
                                                                             static_cast<CFIndex>(_hit.bytes_len))
                                                               : CFRangeMake(-1, 0);
            const ContentMatchMeta meta{
                .line = _hit.line_number,
                .count = _hit.match_count,
                .count_capped = _hit.match_count_capped,
                .snippet = _hit.snippet,
                .snippet_offset = _hit.snippet_match_offset,
                .snippet_len = _hit.snippet_match_len,
            };
            _found(_hit.name, _hit.dir_path.c_str(), *host, content_pos, _hit.has_stat ? &_hit.st : nullptr, &meta);
        };
        const bool ok = engine->Go(m_Path, filter, found, _finish, look_in);
        if( !ok ) {
            const std::lock_guard lock{m_SearchState->engine_mutex};
            m_SearchState->parallel_content_search.reset();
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

    auto engine = std::make_shared<nc::core::ParallelFileSearch>();
    {
        const std::lock_guard lock{m_SearchState->engine_mutex};
        m_SearchState->parallel_file_search = engine;
    }
    const auto found = [host, _found](const nc::core::ParallelFileSearch::Hit &_hit) {
        _found(
            _hit.name, _hit.dir_path.c_str(), *host, CFRangeMake(-1, 0), _hit.has_stat ? &_hit.st : nullptr, nullptr);
    };
    const bool ok = engine->Go(m_Path, filter, found, _finish, look_in);
    if( !ok ) {
        const std::lock_guard lock{m_SearchState->engine_mutex};
        m_SearchState->parallel_file_search.reset();
    }
    return ok;
}

- (IBAction)OnSearch:(id) [[maybe_unused]] _sender
{
    using nc::utility::FileMask;
    if( m_SearchingNow || [self searchIsRunning] ) {
        [self stopSearch];
        return;
    }

    // Reclaim any finished previous parallel engines and invalidate stale timers before launching a new search.
    [m_BatchDrainTimer invalidate];
    m_BatchDrainTimer = nil;
    [m_LookingInPathUpdateTimer invalidate];
    m_LookingInPathUpdateTimer = nil;
    const auto state = m_SearchState;
    {
        const std::lock_guard lock{state->vfs_mgr_mutex};
        state->vfs_instance_manager = self.vfsInstanceManager;
    }
    const uint64_t search_gen = state->search_generation.fetch_add(1, std::memory_order_acq_rel) + 1;
    m_SortGeneration.fetch_add(1, std::memory_order_acq_rel);
    m_PendingSortCompletion = nil;
    m_PendingSortCompletionGen = 0;
    [self detachAndStopSearchEnginesReplaceFileSearch:true];

    m_FoundItems.clear();
    m_SortedIndices.clear();
    [self.TableView reloadData];
    m_FocusedItem.reset();
    m_FocusedItemIsReg = false;
    [self syncUIState];
    [self setupReturnKey];
    state->queued_results_count.store(0, std::memory_order_relaxed);
    {
        const std::lock_guard lock{state->batch_mutex};
        state->pending_batch.clear();
        state->pending_batch_generation = search_gen;
    }

    std::shared_ptr<SearchForFiles> current_file_search;
    {
        const std::lock_guard lock{state->engine_mutex};
        current_file_search = state->file_search;
    }

    // by default - clear any all filter
    current_file_search->ClearFilters();

    // set the filename filter if any is specified
    const auto filename_mask = [self filenameEffectiveMask];
    const auto filename_mask_type = [self filenameMaskType];
    if( !filename_mask.empty() ) {
        current_file_search->SetFilterName(FileMask{filename_mask, filename_mask_type});

        // memorize the query
        FindFilesMask history_entry;
        history_entry.string = filename_mask;
        history_entry.type = m_RegexSearch ? nc::panel::FindFilesMask::RegEx : nc::panel::FindFilesMask::Classic;
        [self insertFindFilesMaskIntoHistory:history_entry];
    }

    const auto text_query = self.textSearchField.stringValue ? self.textSearchField.stringValue : @"";
    m_LastSearchHadContent = (text_query.length != 0);
    if( text_query.length != 0 && m_RegexTextSearch && !m_TextRegexIsOk ) {
        return;
    }
    if( text_query.length ) {
        SearchForFiles::FilterContent filter_content;
        filter_content.text = text_query.fileSystemRepresentationSafe;
        filter_content.encoding = m_TextSearchEncoding;
        filter_content.case_sensitive = m_CaseSensitiveTextSearch;
        filter_content.whole_phrase = m_WholePhraseTextSearch;
        filter_content.not_containing = m_NotContainingTextSearch;
        current_file_search->SetFilterContent(filter_content);

        // memorize the query
        m_TextHistory->insert_unique(filter_content.text);
    }

    current_file_search->SetFilterSize(self.searchFilterSizeFromUI);

    const std::string base_rel_prefix = fmt::format("{}{}", m_Host->JunctionPath(), m_Path);
    __weak FindFilesSheetController *const weak_self = self;
    auto found_with_stat_callback = [state, search_gen, base_rel_prefix](std::string_view _filename,
                                                                         const char *_in_path,
                                                                         VFSHost &_in_host,
                                                                         CFRange _cont_pos,
                                                                         const VFSStat *_known_stat,
                                                                         const ContentMatchMeta *_match_meta) {
        if( state->search_generation.load(std::memory_order_acquire) != search_gen )
            return;
        const size_t total_queued = state->queued_results_count.fetch_add(1, std::memory_order_relaxed) + 1;
        if( total_queued > static_cast<size_t>(g_MaximumSearchResults) ) {
            state->StopEngines();
            return;
        }

        FindFilesSheetControllerFoundItem it;
        it.host = _in_host.SharedPtr();
        it.filename = _filename;
        it.dir_path = ensure_no_tr_slash(_in_path);
        it.full_filename = ensure_tr_slash(_in_path) + it.filename;
        it.content_pos = _cont_pos;
        it.rel_path = to_relative_path(it.host, ensure_tr_slash(_in_path), base_rel_prefix);
        if( _match_meta != nullptr ) {
            it.match_line = _match_meta->line;
            it.match_count = _match_meta->count;
            it.match_count_capped = _match_meta->count_capped;
            it.match_snippet = _match_meta->snippet;
            it.match_snippet_offset = _match_meta->snippet_offset;
            it.match_snippet_len = _match_meta->snippet_len;
        }

        if( _known_stat != nullptr ) {
            it.st = *_known_stat;
            const std::lock_guard lock{state->batch_mutex};
            if( state->pending_batch_generation == search_gen )
                state->pending_batch.push_back(std::move(it));
        }
        else {
            auto stat_block = [state, search_gen, it = std::move(it)]() mutable {
                if( state->search_generation.load(std::memory_order_acquire) != search_gen )
                    return;
                it.st = it.host->Stat(it.full_filename, 0).value_or(VFSStat{});
                const std::lock_guard lock{state->batch_mutex};
                if( state->pending_batch_generation == search_gen )
                    state->pending_batch.push_back(std::move(it));
            };

            if( _in_host.IsNativeFS() )
                state->stat_group.Run(std::move(stat_block));
            else
                state->stat_queue.Run(std::move(stat_block));
        }

        if( total_queued >= static_cast<size_t>(g_MaximumSearchResults) )
            state->StopEngines();
    };
    auto found_callback = [found_with_stat_callback](
                              std::string_view _filename, const char *_in_path, VFSHost &_in_host, CFRange _cont_pos) {
        found_with_stat_callback(_filename, _in_path, _in_host, _cont_pos, nullptr, nullptr);
    };
    auto finish_callback = [state, search_gen, weak_self] {
        [FindFilesSheetController finishSearchState:state generation:search_gen controller:weak_self];
    };
    auto lookin_in_callback = [state, search_gen](const char *_path, VFSHost &_in_host) {
        if( state->search_generation.load(std::memory_order_acquire) != search_gen )
            return;
        auto verbose_path = _in_host.MakePathVerbose(_path);
        const auto lock = std::lock_guard{state->looking_in_mutex};
        state->looking_in_path = std::move(verbose_path);
    };
    const std::weak_ptr<SearchForFiles> weak_file_search = current_file_search;
    auto spawn_archive_callback = [state, search_gen, weak_file_search](const char *_for_path,
                                                                        VFSHost &_in_host) -> VFSHostPtr {
        const std::string_view extension = nc::utility::PathManip::Extension(_for_path);
        if( extension.empty() || !nc::panel::IsExtensionInArchivesWhitelist(extension) )
            return nullptr;
        auto host = nc::vfs::VFSArchiveProxy::OpenFileAsArchive(
            _for_path, _in_host.SharedPtr(), nullptr, [state, search_gen, weak_file_search] {
                const auto fs = weak_file_search.lock();
                return state->search_generation.load(std::memory_order_acquire) != search_gen || !fs || fs->IsStopped();
            });
        if( host ) {
            const std::lock_guard lock{state->vfs_mgr_mutex};
            if( state->vfs_instance_manager != nullptr )
                state->vfs_instance_manager->TameVFS(host);
        }
        return host;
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
        started = current_file_search->Go(m_Path,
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
    [self setupReturnKey];
}

- (void)updateLookingInByTimer:(NSTimer *) [[maybe_unused]] theTimer
{
    NSString *new_title;
    {
        auto lock = std::lock_guard{m_SearchState->looking_in_mutex};
        new_title = [NSString stringWithUTF8StdString:m_SearchState->looking_in_path];
    }
    self.LookingIn.stringValue = new_title;
}

- (void)drainBatchForGeneration:(uint64_t)_generation reload:(bool)_reload
{
    dispatch_assert_main_queue();
    if( m_SearchState->search_generation.load(std::memory_order_acquire) != _generation )
        return;

    std::vector<FindFilesSheetControllerFoundItem> batch;
    {
        const std::lock_guard lock{m_SearchState->batch_mutex};
        if( m_SearchState->pending_batch_generation != _generation || m_SearchState->pending_batch.empty() )
            return;
        batch.swap(m_SearchState->pending_batch);
    }

    const size_t base = m_FoundItems.size();
    m_FoundItems.reserve(base + batch.size());
    m_SortedIndices.reserve(m_SortedIndices.size() + batch.size());
    for( size_t i = 0; i < batch.size(); ++i ) {
        m_FoundItems.push_back(std::move(batch[i]));
        m_SortedIndices.push_back(base + i);
    }

    if( _reload ) {
        [self.TableView reloadData];
        [self syncUIState];
    }
}

- (void)UpdateByTimer:(NSTimer *) [[maybe_unused]] theTimer
{
    [self drainBatchForGeneration:m_SearchState->search_generation.load(std::memory_order_acquire) reload:true];
}

- (const FindFilesSheetControllerFoundItem *)selectedItem
{
    if( !m_DoubleClickedItem.has_value() )
        return nullptr;
    return &(*m_DoubleClickedItem);
}

- (IBAction)doubleClick:(id) [[maybe_unused]] table
{
    NSInteger row = [self.TableView clickedRow];
    if( row < 0 || static_cast<size_t>(row) >= m_SortedIndices.size() )
        return;
    const size_t idx = m_SortedIndices[static_cast<size_t>(row)];
    if( idx >= m_FoundItems.size() )
        return;
    m_DoubleClickedItem = m_FoundItems[idx];
    [self OnClose:self];
}

- (void)refreshFocusedItemFromSelection
{
    const NSInteger row = [self.TableView selectedRow];
    if( row >= 0 && static_cast<size_t>(row) < m_SortedIndices.size() ) {
        const size_t idx = m_SortedIndices[static_cast<size_t>(row)];
        if( idx < m_FoundItems.size() ) {
            m_FocusedItem = m_FoundItems[idx];
            m_FocusedItemIsReg = (m_FocusedItem->st.mode & S_IFMT) == S_IFREG;
        }
        else {
            m_FocusedItem.reset();
            m_FocusedItemIsReg = false;
        }
    }
    else {
        m_FocusedItem.reset();
        m_FocusedItemIsReg = false;
    }
    if( self.isWindowLoaded )
        [self syncUIState];
}

- (void)tableViewSelectionDidChange:(NSNotification *) [[maybe_unused]] aNotification
{
    [self refreshFocusedItemFromSelection];
}

- (IBAction)OnGoToFile:(id) [[maybe_unused]] sender
{
    if( m_FocusedItem.has_value() ) {
        m_DoubleClickedItem = m_FocusedItem;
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
    if( row_index < 0 || static_cast<size_t>(row_index) >= m_SortedIndices.size() )
        return;
    const size_t idx = m_SortedIndices[static_cast<size_t>(row_index)];
    if( idx >= m_FoundItems.size() )
        return;

    const FindFilesSheetControllerFoundItem &data = m_FoundItems[idx];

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

    // validate the content regex if enabled
    NSString *const text_val = self.textSearchField.stringValue ?: @"";
    if( m_RegexTextSearch && text_val.length > 0 ) {
        const std::string utf8 = text_val.fileSystemRepresentationSafe;
        if( const auto err = nc::core::ParallelContentSearch::ValidateRegex(
                utf8, m_CaseSensitiveTextSearch, m_WholePhraseTextSearch) ) {
            m_TextRegexError = [NSString stringWithUTF8StdString:*err];
            self.textRegexIsOk = false;
        }
        else {
            m_TextRegexError = nil;
            self.textRegexIsOk = true;
        }
    }
    else {
        m_TextRegexError = nil;
        self.textRegexIsOk = true;
    }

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
        results.reserve(m_SortedIndices.size());
        for( const size_t idx : m_SortedIndices ) {
            if( idx >= m_FoundItems.size() )
                continue;
            const auto &data = m_FoundItems[idx];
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

    if( !m_SearchingNow && !m_FoundItems.empty() && !m_UIChanged ) {
        self.GoToButton.keyEquivalent = @"\r";
    }
    else {
        // either searching, never searched, or didn't find anything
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

    const auto text_regex = [menu addItemWithTitle:NSLocalizedString(@"Regular Expression", "")
                                            action:@selector(onTextMenuRegExClicked:)
                                     keyEquivalent:@""];
    text_regex.state = m_RegexTextSearch ? NSControlStateValueOn : NSControlStateValueOff;
    text_regex.indentationLevel = 1;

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

- (void)onTextMenuRegExClicked:(id)_sender
{
    m_RegexTextSearch = !m_RegexTextSearch;
    StateConfig().Set(g_StateTextRegex, m_RegexTextSearch);
    self.TextRegexButton.state = m_RegexTextSearch ? NSControlStateValueOn : NSControlStateValueOff;
    [self updateTextMenu];
    [self onSearchSettingsUIChanged:_sender];
}

- (IBAction)onTextRegexCheckboxClicked:(id)_sender
{
    m_RegexTextSearch = (self.TextRegexButton.state == NSControlStateValueOn);
    StateConfig().Set(g_StateTextRegex, m_RegexTextSearch);
    [self updateTextMenu];
    [self onSearchSettingsUIChanged:_sender];
}

- (IBAction)onSkipBinaryCheckboxClicked:(id)_sender
{
    m_SkipBinaryContentSearch = (self.SkipBinaryButton.state == NSControlStateValueOn);
    StateConfig().Set(g_StateSkipBinary, m_SkipBinaryContentSearch);
    [self onSearchSettingsUIChanged:_sender];
}

- (IBAction)onRespectGitignoreCheckboxClicked:(id)_sender
{
    m_RespectGitignore = (self.RespectGitignoreButton.state == NSControlStateValueOn);
    StateConfig().Set(g_StateRespectGitignore, m_RespectGitignore);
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

- (BOOL)control:(NSControl *)_control textView:(NSTextView *)_text_view doCommandBySelector:(SEL)_sel
{
    if( _text_view.hasMarkedText )
        return false;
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
    if( _sel == @selector(cancelOperation:) ) {
        if( _control == self.maskSearchField || _control == self.textSearchField ) {
            if( _text_view.string.length > 0 || _control.stringValue.length > 0 ) {
                _control.stringValue = @"";
                if( _text_view.string.length > 0 )
                    _text_view.string = @"";
                [self onSearchSettingsUIChanged:_control];
                return true;
            }
        }
        [self cancelOperation:self];
        return true;
    }
    return false;
}

@end
