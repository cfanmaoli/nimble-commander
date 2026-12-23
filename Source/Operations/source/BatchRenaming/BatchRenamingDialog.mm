// Copyright (C) 2015-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Base/KeyCodes.h>
#include <CUI/Alert.h>
#include <CUI/OverlayScrollView.h>
using namespace nc::base::keycodes;
#include <Utility/SheetWithHotkeys.h>
#include "BatchRenamingDialog.h"
#include "BatchRenamingRangeSelectionPopover.h"
#include "BatchRenamingScheme.h"
#include <Operations/Localizable.h>
#include <Base/dispatch_cpp.h>
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>
#include "../Internal.h"
#include <Base/UnorderedUtil.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <memory>

static NSString *_Nonnull const g_BatchRenamingDialogTableViewDataType =
    @"com.magnumbytes.nc.ops.BatchRenameSheetControllerPrivateTableViewDataType";

[[clang::no_destroy]] static const ankerl::unordered_dense::map<long, NSString *> g_BatchRenamingDialogInsertSnippets =
    {
        {101, @"[N]"},        //
        {102, @"[N1]"},       //
        {103, @"[N2-5]"},     //
        {104, @"[N2,5]"},     //
        {105, @"[N2-]"},      //
        {106, @"[N02-9]"},    //
        {107, @"[N 2-9]"},    //
        {108, @"[N-8,5]"},    //
        {109, @"[N-8-5]"},    //
        {110, @"[N2--5]"},    //
        {111, @"[N-5-]"},     //
        {201, @"[E]"},        //
        {202, @"[E1]"},       //
        {203, @"[E2-5]"},     //
        {204, @"[E2,5]"},     //
        {205, @"[E2-]"},      //
        {206, @"[E02-9]"},    //
        {207, @"[E 2-9]"},    //
        {208, @"[E-8,5]"},    //
        {209, @"[E-8-5]"},    //
        {210, @"[E2--5]"},    //
        {211, @"[E-5-]"},     //
        {301, @"[d]"},        //
        {302, @"[Y]"},        //
        {303, @"[y]"},        //
        {304, @"[M]"},        //
        {305, @"[D]"},        //
        {306, @"[t]"},        //
        {307, @"[h]"},        //
        {308, @"[m]"},        //
        {309, @"[s]"},        //
        {401, @"[U]"},        //
        {402, @"[L]"},        //
        {403, @"[F]"},        //
        {404, @"[n]"},        //
        {501, @"[C]"},        //
        {502, @"[C10]"},      //
        {503, @"[C10+2]"},    //
        {504, @"[C10+2/1]"},  //
        {505, @"[C10+2/1:5"}, //
        {601, @"[A]"},        //
        {602, @"[["},         //
        {603, @"]]"},         //
        {701, @"[A]"},        //
        {702, @"[A1]"},       //
        {703, @"[A2-5]"},     //
        {704, @"[A2,5]"},     //
        {705, @"[A2-]"},      //
        {706, @"[A02-9]"},    //
        {707, @"[A 2-9]"},    //
        {708, @"[A-8,5]"},    //
        {709, @"[A-8-5]"},    //
        {710, @"[A2--5]"},    //
        {711, @"[A-5-]"},     //
        {801, @"[P]"},        //
        {802, @"[P1]"},       //
        {803, @"[P2-5]"},     //
        {804, @"[P2,5]"},     //
        {805, @"[P2-]"},      //
        {806, @"[P02-9]"},    //
        {807, @"[P 2-9]"},    //
        {808, @"[P-8,5]"},    //
        {809, @"[P-8-5]"},    //
        {810, @"[P2--5]"},    //
        {811, @"[P-5-]"},     //
        {901, @"[G]"},        //
        {902, @"[G1]"},       //
        {903, @"[G2-5]"},     //
        {904, @"[G2,5]"},     //
        {905, @"[G2-]"},      //
        {906, @"[G02-9]"},    //
        {907, @"[G 2-9]"},    //
        {908, @"[G-8,5]"},    //
        {909, @"[G-8-5]"},    //
        {910, @"[G2--5]"},    //
        {911, @"[G-5-]"},     //
};

@interface NCOpsBatchRenamingDialog () <NSWindowDelegate>

@property(strong, nonatomic) NSTableView *_Nonnull FilenamesTable;
@property(strong, nonatomic) NSComboBox *_Nonnull FilenameMask;
@property(strong, nonatomic) NSComboBox *_Nonnull SearchForComboBox;
@property(strong, nonatomic) NSComboBox *_Nonnull ReplaceWithComboBox;
@property(strong, nonatomic) NSButton *_Nonnull SearchCaseSensitive;
@property(strong, nonatomic) NSButton *_Nonnull SearchOnlyOnce;
@property(strong, nonatomic) NSButton *_Nonnull SearchInExtension;
@property(strong, nonatomic) NSButton *_Nonnull SearchWithRegExp;
@property(strong, nonatomic) NSPopUpButton *_Nonnull CaseProcessing;
@property(strong, nonatomic) NSButton *_Nonnull CaseProcessingWithExtension;
@property(strong, nonatomic) NSPopUpButton *_Nonnull CounterDigits;
@property(strong, nonatomic) NSTextField *_Nonnull counterStartsAtTextField;
@property(strong, nonatomic) NSStepper *_Nonnull counterStartsAtStepper;
@property(strong, nonatomic) NSTextField *_Nonnull counterStepsByTextField;
@property(strong, nonatomic) NSStepper *_Nonnull counterStepsByStepper;
@property(strong, nonatomic) NSButton *_Nonnull InsertNameRangePlaceholderButton;
@property(strong, nonatomic) NSButton *_Nonnull InsertPlaceholderMenuButton;
@property(strong, nonatomic) NSMenu *_Nonnull InsertPlaceholderMenu;
@property(strong, nonatomic) NSButton *_Nonnull OkButton;
@property(nonatomic, readwrite) int CounterStartsAt;
@property(nonatomic, readwrite) int CounterStepsBy;

- (IBAction)OnFilenameMaskChanged:(id _Nullable)_sender;
- (IBAction)OnInsertNamePlaceholder:(id _Nullable)_sender;
- (IBAction)OnInsertNameRangePlaceholder:(id _Nullable)_sender;
- (IBAction)OnInsertCounterPlaceholder:(id _Nullable)_sender;
- (IBAction)OnInsertExtensionPlaceholder:(id _Nullable)_sender;
- (IBAction)OnInsertDatePlaceholder:(id _Nullable)_sender;
- (IBAction)OnInsertTimePlaceholder:(id _Nullable)_sender;
- (IBAction)OnInsertMenu:(id _Nullable)_sender;
- (IBAction)OnInsertPlaceholderFromMenu:(id _Nullable)_sender;

- (IBAction)OnSearchForChanged:(id _Nullable)_sender;
- (IBAction)OnReplaceWithChanged:(id _Nullable)_sender;
- (IBAction)OnSearchReplaceOptionsChanged:(id _Nullable)_sender;
- (IBAction)OnCaseProcessingChanged:(id _Nullable)_sender;
- (IBAction)OnCounterSettingsChanged:(id _Nullable)_sender;

- (IBAction)OnOK:(id _Nullable)_sender;
- (IBAction)OnCancel:(id _Nullable)_sender;

@end

using SourceReverseMappingStorage =
    ankerl::unordered_dense::map<std::string, size_t, nc::UnorderedStringHashEqual, nc::UnorderedStringHashEqual>;

namespace {

void ComputeRenamedFilenames(const nc::ops::BatchRenamingScheme &_scheme,
                             const std::vector<nc::ops::BatchRenamingScheme::FileInfo> &_infos,
                             const SourceReverseMappingStorage &_source_map,
                             const std::atomic<uint64_t> *_Nullable _latest_gen,
                             uint64_t _expected_gen,
                             std::vector<NSString *> &_out_names,
                             std::vector<bool> &_out_valid,
                             bool &_out_all_valid,
                             bool &_out_cancelled)
{
    const size_t n = _infos.size();
    _out_cancelled = false;
    _out_names.clear();
    _out_names.reserve(n);
    std::vector<std::string> utf8_names;
    utf8_names.reserve(n);

    SourceReverseMappingStorage dest_reverse_mapping;
    dest_reverse_mapping.reserve(n);

    @autoreleasepool {
        for( size_t index = 0; index != n; ++index ) {
            if( _latest_gen != nullptr && (index & 255u) == 0 &&
                _latest_gen->load(std::memory_order_acquire) != _expected_gen ) {
                _out_cancelled = true;
                return;
            }
            NSString *const renamed_name = _scheme.Rename(_infos[index], static_cast<int>(index)) ?: @"";
            _out_names.emplace_back(renamed_name);
            const char *const utf8 = renamed_name.UTF8String;
            utf8_names.emplace_back(utf8 != nullptr ? utf8 : "");
            dest_reverse_mapping.emplace(utf8_names.back(), index);
        }
    }

    _out_valid.assign(n, true);
    bool all_valid = true;
    for( size_t index = 0; index != n; ++index ) {
        if( _latest_gen != nullptr && (index & 255u) == 0 &&
            _latest_gen->load(std::memory_order_acquire) != _expected_gen ) {
            _out_cancelled = true;
            return;
        }
        bool is_valid = true;
        if( utf8_names[index].empty() ) {
            is_valid = false;
        }
        else {
            const auto source_reverse_it = _source_map.find(utf8_names[index]);
            if( source_reverse_it != _source_map.end() && source_reverse_it->second != index )
                is_valid = false;

            const auto dest_reverse_it = dest_reverse_mapping.find(utf8_names[index]);
            if( dest_reverse_it != dest_reverse_mapping.end() && dest_reverse_it->second != index )
                is_valid = false;
        }
        if( !is_valid ) {
            _out_valid[index] = false;
            all_valid = false;
        }
    }
    _out_all_valid = all_valid;
}

} // namespace

@implementation NCOpsBatchRenamingDialog {
    std::vector<nc::ops::BatchRenamingScheme::FileInfo> m_FileInfos;
    SourceReverseMappingStorage m_SourceReverseMapping;
    std::shared_ptr<const std::vector<nc::ops::BatchRenamingScheme::FileInfo>> m_FileInfosSnapshot;
    std::shared_ptr<const SourceReverseMappingStorage> m_SourceReverseMappingSnapshot;

    std::vector<NSString *> m_RenamedNames;
    std::vector<bool> m_RowValid;
    bool m_HasSyntaxError;
    uint64_t m_PreviewGeneration;
    std::shared_ptr<std::atomic<uint64_t>> m_LatestGeneration;

    NSPopover *m_Popover;
    int m_CounterStartsAt;
    int m_CounterStepsBy;
    bool m_IsValidRenaming;

    std::vector<std::string> m_ResultSource;
    std::vector<std::string> m_ResultDestination;

    NCUtilSimpleComboBoxPersistentDataSource *m_RenamePatternDataSource;
    NCUtilSimpleComboBoxPersistentDataSource *m_SearchForDataSource;
    NCUtilSimpleComboBoxPersistentDataSource *m_ReplaceWithDataSource;
}

@synthesize CounterStartsAt = m_CounterStartsAt;
@synthesize CounterStepsBy = m_CounterStepsBy;
@synthesize filenamesSource = m_ResultSource;
@synthesize filenamesDestination = m_ResultDestination;
@synthesize renamePatternDataSource = m_RenamePatternDataSource;
@synthesize searchForDataSource = m_SearchForDataSource;
@synthesize replaceWithDataSource = m_ReplaceWithDataSource;
@synthesize isValidRenaming = m_IsValidRenaming;
@synthesize FilenamesTable;
@synthesize FilenameMask;
@synthesize SearchForComboBox;
@synthesize ReplaceWithComboBox;
@synthesize SearchCaseSensitive;
@synthesize SearchOnlyOnce;
@synthesize SearchInExtension;
@synthesize SearchWithRegExp;
@synthesize CaseProcessing;
@synthesize CaseProcessingWithExtension;
@synthesize CounterDigits;
@synthesize counterStartsAtTextField;
@synthesize counterStartsAtStepper;
@synthesize counterStepsByTextField;
@synthesize counterStepsByStepper;
@synthesize InsertNameRangePlaceholderButton;
@synthesize InsertPlaceholderMenuButton;
@synthesize InsertPlaceholderMenu;
@synthesize OkButton;

- (instancetype _Nonnull)initWithItems:(std::vector<VFSListingItem>)_items
{
    self = [super initWithWindowNibName:@""];
    if( self ) {
        if( _items.empty() )
            throw std::logic_error("empty files list");

        m_FileInfos.reserve(_items.size());
        m_ResultSource.reserve(_items.size());
        m_RenamedNames.reserve(_items.size());
        m_RowValid.assign(_items.size(), true);
        m_HasSyntaxError = false;
        m_PreviewGeneration = 0;
        m_LatestGeneration = std::make_shared<std::atomic<uint64_t>>(0);

        for( auto &entry : _items ) {
            m_FileInfos.emplace_back(entry);
            m_ResultSource.emplace_back(entry.Directory() + std::string{entry.Filename()});
            m_RenamedNames.emplace_back(entry.FilenameNS());
        }

        m_SourceReverseMapping.reserve(m_FileInfos.size());
        for( size_t i = 0; i != m_FileInfos.size(); ++i )
            m_SourceReverseMapping.emplace(m_FileInfos[i].filename.UTF8String, i);

        m_CounterStartsAt = 1;
        m_CounterStepsBy = 1;
        m_IsValidRenaming = true;
    }
    return self;
}

- (void)setIsValidRenaming:(bool)_valid
{
    m_IsValidRenaming = _valid;
    if( self.isWindowLoaded )
        self.OkButton.enabled = _valid;
}

- (NSMenu *_Nonnull)buildInsertPlaceholderMenu
{
    using namespace nc::ops;
    NSMenu *const menu = [[NSMenu alloc] initWithTitle:@""];

    struct Entry {
        NSInteger tag;
        NSString *title;
    };

    auto add_submenu = ^(NSString *title, const Entry *entries, size_t count) {
      NSMenuItem *const top = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
      NSMenu *const sub = [[NSMenu alloc] initWithTitle:title];
      for( size_t i = 0; i < count; ++i ) {
          NSMenuItem *const it = [[NSMenuItem alloc] initWithTitle:entries[i].title
                                                            action:@selector(OnInsertPlaceholderFromMenu:)
                                                     keyEquivalent:@""];
          it.target = self;
          it.tag = entries[i].tag;
          [sub addItem:it];
      }
      top.submenu = sub;
      [menu addItem:top];
    };

    const Entry name_entries[] = {
        {.tag = 101, .title = NSLocalizedString(@"[N] Name", "")},
        {.tag = 102, .title = NSLocalizedString(@"[Nx] The xth character of the name", "")},
        {.tag = 103, .title = NSLocalizedString(@"[Nx-y] Characters from the xth to the yth", "")},
        {.tag = 104, .title = NSLocalizedString(@"[Nx,y] y characters starting from the xth", "")},
        {.tag = 105, .title = NSLocalizedString(@"[Nx-] Characters starting from the xth", "")},
        {.tag = 106, .title = NSLocalizedString(@"[N0x-y] Characters from the xth to the yth, padded with zeros", "")},
        {.tag = 107, .title = NSLocalizedString(@"[N x-y] Characters from the xth to the yth, padded with spaces", "")},
        {.tag = 108, .title = NSLocalizedString(@"[N-x,y] y characters starting from the xth-last", "")},
        {.tag = 109, .title = NSLocalizedString(@"[N-x-y] Characters from the x-last to the y-last character", "")},
        {.tag = 110, .title = NSLocalizedString(@"[Nx--y] Characters from the xth to the yth-last", "")},
        {.tag = 111, .title = NSLocalizedString(@"[N-x-] Characters starting from the xth-last", "")},
    };
    add_submenu(NSLocalizedString(@"Insert Name", ""), name_entries, std::size(name_entries));

    const Entry ext_entries[] = {
        {.tag = 201, .title = NSLocalizedString(@"[E] Extension", "")},
        {.tag = 202, .title = NSLocalizedString(@"[Ex] xth character of the extension", "")},
        {.tag = 203, .title = NSLocalizedString(@"[Ex-y] Characters from the xth to the yth", "")},
        {.tag = 204, .title = NSLocalizedString(@"[Ex,y] y characters starting from the xth", "")},
        {.tag = 205, .title = NSLocalizedString(@"[Ex-] Characters starting from the xth", "")},
        {.tag = 206, .title = NSLocalizedString(@"[E0x-y] Characters from the xth to the yth, padded with zeros", "")},
        {.tag = 207, .title = NSLocalizedString(@"[E x-y] Characters from the xth to the yth, padded with spaces", "")},
        {.tag = 208, .title = NSLocalizedString(@"[E-x,y] y characters starting from the xth-last", "")},
        {.tag = 209, .title = NSLocalizedString(@"[E-x-y] Characters from the xth-last to the yth-last", "")},
        {.tag = 210, .title = NSLocalizedString(@"[Ex--y] Characters from the xth to the yth-last", "")},
        {.tag = 211, .title = NSLocalizedString(@"[E-x-] Characters starting from the xth-last", "")},
    };
    add_submenu(NSLocalizedString(@"Insert Extension", ""), ext_entries, std::size(ext_entries));

    const Entry filename_entries[] = {
        {.tag = 701, .title = NSLocalizedString(@"[A] Filename", "")},
        {.tag = 702, .title = NSLocalizedString(@"[Ax] xth character of the filename", "")},
        {.tag = 703, .title = NSLocalizedString(@"[Ax-y] Characters from the xth to the yth", "")},
        {.tag = 704, .title = NSLocalizedString(@"[Ax,y] y characters starting from the xth", "")},
        {.tag = 705, .title = NSLocalizedString(@"[Ax-] Characters starting from the xth", "")},
        {.tag = 706, .title = NSLocalizedString(@"[A0x-y] Characters from the xth to the yth, padded with zeros", "")},
        {.tag = 707, .title = NSLocalizedString(@"[A x-y] Characters from the xth to the yth, padded with spaces", "")},
        {.tag = 708, .title = NSLocalizedString(@"[A-x,y] y characters starting from the xth-last", "")},
        {.tag = 709, .title = NSLocalizedString(@"[A-x-y] Characters from the xth-last to the yth-last", "")},
        {.tag = 710, .title = NSLocalizedString(@"[Ax--y] Characters from the xth to the yth-last", "")},
        {.tag = 711, .title = NSLocalizedString(@"[A-x-] Characters starting from the xth-last", "")},
    };
    add_submenu(NSLocalizedString(@"Insert Filename", ""), filename_entries, std::size(filename_entries));

    const Entry parent_entries[] = {
        {.tag = 801, .title = NSLocalizedString(@"[P] Parent filename", "")},
        {.tag = 802, .title = NSLocalizedString(@"[Px] xth character of the filename", "")},
        {.tag = 803, .title = NSLocalizedString(@"[Px-y] Characters from the xth to the yth", "")},
        {.tag = 804, .title = NSLocalizedString(@"[Px,y] y characters starting from the xth", "")},
        {.tag = 805, .title = NSLocalizedString(@"[Px-] Characters starting from the xth", "")},
        {.tag = 806, .title = NSLocalizedString(@"[P0x-y] Characters from the xth to the yth, padded with zeros", "")},
        {.tag = 807, .title = NSLocalizedString(@"[P x-y] Characters from the xth to the yth, padded with spaces", "")},
        {.tag = 808, .title = NSLocalizedString(@"[P-x,y] y characters starting from the xth-last", "")},
        {.tag = 809, .title = NSLocalizedString(@"[P-x-y] Characters from the xth-last to the yth-last", "")},
        {.tag = 810, .title = NSLocalizedString(@"[Px--y] Characters from the xth to the yth-last", "")},
        {.tag = 811, .title = NSLocalizedString(@"[P-x-] Characters starting from the xth-last", "")},
    };
    add_submenu(NSLocalizedString(@"Insert Parent Filename", ""), parent_entries, std::size(parent_entries));

    const Entry grandparent_entries[] = {
        {.tag = 901, .title = NSLocalizedString(@"[G] Grandparent filename", "")},
        {.tag = 902, .title = NSLocalizedString(@"[Gx] xth character of the filename", "")},
        {.tag = 903, .title = NSLocalizedString(@"[Gx-y] Characters from the xth to the yth", "")},
        {.tag = 904, .title = NSLocalizedString(@"[Gx,y] y characters starting from the xth", "")},
        {.tag = 905, .title = NSLocalizedString(@"[Gx-] Characters starting from the xth", "")},
        {.tag = 906, .title = NSLocalizedString(@"[G0x-y] Characters from the xth to the yth, padded with zeros", "")},
        {.tag = 907, .title = NSLocalizedString(@"[G x-y] Characters from the xth to the yth, padded with spaces", "")},
        {.tag = 908, .title = NSLocalizedString(@"[G-x,y] y characters starting from the xth-last", "")},
        {.tag = 909, .title = NSLocalizedString(@"[G-x-y] Characters from the xth-last to the yth-last", "")},
        {.tag = 910, .title = NSLocalizedString(@"[Gx--y] Characters from the xth to the yth-last", "")},
        {.tag = 911, .title = NSLocalizedString(@"[G-x-] Characters starting from the xth-last", "")},
    };
    add_submenu(
        NSLocalizedString(@"Insert Grandparent Filename", ""), grandparent_entries, std::size(grandparent_entries));

    [menu addItem:NSMenuItem.separatorItem];

    const Entry time_entries[] = {
        {.tag = 301, .title = NSLocalizedString(@"[d] Localized date", "")},
        {.tag = 302, .title = NSLocalizedString(@"[Y] Year in 4-digit format", "")},
        {.tag = 303, .title = NSLocalizedString(@"[y] Year in 2-digit format", "")},
        {.tag = 304, .title = NSLocalizedString(@"[M] Month in 2-digit format", "")},
        {.tag = 305, .title = NSLocalizedString(@"[D] Day in 2-digit format", "")},
        {.tag = 306, .title = NSLocalizedString(@"[t] Localized time", "")},
        {.tag = 307, .title = NSLocalizedString(@"[h] Hours in 2-digit, 24-hour format", "")},
        {.tag = 308, .title = NSLocalizedString(@"[m] Minutes in 2-digit format", "")},
        {.tag = 309, .title = NSLocalizedString(@"[s] Seconds in 2-digit format", "")},
    };
    add_submenu(NSLocalizedString(@"Insert Time", ""), time_entries, std::size(time_entries));

    const Entry counter_entries[] = {
        {.tag = 501, .title = NSLocalizedString(@"[C] Default counter", "")},
        {.tag = 502, .title = NSLocalizedString(@"[Cx] Counter starting at x", "")},
        {.tag = 503, .title = NSLocalizedString(@"[Cx+y] -\"\"-, stepping by y ", "")},
        {.tag = 504, .title = NSLocalizedString(@"[Cx+y/z] -\"\"-, every z files", "")},
        {.tag = 505, .title = NSLocalizedString(@"[Cx+y/z:w] -\"\"-, with width w", "")},
    };
    add_submenu(NSLocalizedString(@"Insert Counter", ""), counter_entries, std::size(counter_entries));

    const Entry case_entries[] = {
        {.tag = 401, .title = NSLocalizedString(@"[U] UPPERCASE", "")},
        {.tag = 402, .title = NSLocalizedString(@"[L] lowercase", "")},
        {.tag = 403, .title = NSLocalizedString(@"[F] Capitalize Each Word", "")},
        {.tag = 404, .title = NSLocalizedString(@"[n] Original case", "")},
    };
    add_submenu(NSLocalizedString(@"Change Case", ""), case_entries, std::size(case_entries));

    const Entry other_entries[] = {
        {.tag = 602, .title = NSLocalizedString(@"[[ Opening square bracket", "")},
        {.tag = 603, .title = NSLocalizedString(@"]] Closing square bracket", "")},
    };
    add_submenu(NSLocalizedString(@"Other", ""), other_entries, std::size(other_entries));

    return menu;
}

- (void)loadWindow
{
    using namespace nc::ops;
    const auto style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
                       NSWindowStyleMaskResizable;
    NCSheetWithHotkeys *const win = [[NCSheetWithHotkeys alloc] initWithContentRect:NSMakeRect(0., 0., 680., 500.)
                                                                          styleMask:style
                                                                            backing:NSBackingStoreBuffered
                                                                              defer:true];
    win.minSize = NSMakeSize(640., 420.);
    win.releasedWhenClosed = false;
    win.allowsToolTipsWhenApplicationIsInactive = false;
    win.autorecalculatesKeyViewLoop = false;
    win.frameAutosaveName = @"BatchRenameSheetController";
    win.delegate = self;

    NSView *const content = win.contentView;
    self.InsertPlaceholderMenu = [self buildInsertPlaceholderMenu];

    auto make_header = ^(NSString *title) {
      NSTextField *const tf = [NSTextField labelWithString:title];
      tf.translatesAutoresizingMaskIntoConstraints = false;
      [content addSubview:tf];
      return tf;
    };
    auto make_small_label = ^(NSString *title, NSTextAlignment align) {
      NSTextField *const tf = [NSTextField labelWithString:title];
      tf.translatesAutoresizingMaskIntoConstraints = false;
      tf.controlSize = NSControlSizeSmall;
      tf.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
      tf.alignment = align;
      [content addSubview:tf];
      return tf;
    };
    auto make_placeholder_btn = ^(NSString *title, SEL action, NSString *tooltip) {
      NSButton *const btn = [NSButton buttonWithTitle:title target:self action:action];
      btn.translatesAutoresizingMaskIntoConstraints = false;
      btn.bezelStyle = NSBezelStyleRounded;
      btn.controlSize = NSControlSizeSmall;
      btn.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
      btn.alignment = NSTextAlignmentLeft;
      btn.toolTip = tooltip;
      [content addSubview:btn];
      return btn;
    };
    auto make_small_check = ^(NSString *title, SEL action, NSString *tooltip, bool on) {
      NSButton *const cb = [NSButton checkboxWithTitle:title target:self action:action];
      cb.translatesAutoresizingMaskIntoConstraints = false;
      cb.controlSize = NSControlSizeSmall;
      cb.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
      cb.state = on ? NSControlStateValueOn : NSControlStateValueOff;
      if( tooltip )
          cb.toolTip = tooltip;
      [content addSubview:cb];
      return cb;
    };
    auto make_hsep = ^() {
      NSBox *const sep = [[NSBox alloc] initWithFrame:NSMakeRect(0., 0., 100., 1.)];
      sep.translatesAutoresizingMaskIntoConstraints = false;
      sep.boxType = NSBoxSeparator;
      [content addSubview:sep];
      return sep;
    };
    auto make_vsep = ^() {
      NSBox *const sep = [[NSBox alloc] initWithFrame:NSMakeRect(0., 0., 1., 100.)];
      sep.translatesAutoresizingMaskIntoConstraints = false;
      sep.boxType = NSBoxSeparator;
      [content addSubview:sep];
      return sep;
    };

    // --- Left column: Rename pattern ---
    NSTextField *const pat_hdr = make_header(NSLocalizedString(@"Rename pattern", ""));

    NSButton *const menu_btn = [NSButton buttonWithImage:[NSImage imageNamed:NSImageNameAddTemplate]
                                                  target:self
                                                  action:@selector(OnInsertMenu:)];
    menu_btn.translatesAutoresizingMaskIntoConstraints = false;
    menu_btn.bordered = false;
    menu_btn.toolTip = @"^A";
    [content addSubview:menu_btn];
    self.InsertPlaceholderMenuButton = menu_btn;

    NSComboBox *const mask_cb = [[NSComboBox alloc] initWithFrame:NSZeroRect];
    mask_cb.translatesAutoresizingMaskIntoConstraints = false;
    mask_cb.toolTip = @"^P";
    mask_cb.delegate = self;
    mask_cb.target = self;
    mask_cb.action = @selector(OnFilenameMaskChanged:);
    [mask_cb setContentHuggingPriority:249. forOrientation:NSLayoutConstraintOrientationHorizontal];
    [content addSubview:mask_cb];
    self.FilenameMask = mask_cb;

    NSButton *const ph_name =
        make_placeholder_btn(NSLocalizedString(@"[N] Name", ""), @selector(OnInsertNamePlaceholder:), @"^N");
    NSButton *const ph_ext =
        make_placeholder_btn(NSLocalizedString(@"[E] Extension", ""), @selector(OnInsertExtensionPlaceholder:), @"^E");
    NSButton *const ph_range =
        make_placeholder_btn(NSLocalizedString(@"[N#-#] Range", ""), @selector(OnInsertNameRangePlaceholder:), @"^R");
    self.InsertNameRangePlaceholderButton = ph_range;
    NSButton *const ph_date =
        make_placeholder_btn(NSLocalizedString(@"[YMD] Date", ""), @selector(OnInsertDatePlaceholder:), @"^D");
    NSButton *const ph_counter =
        make_placeholder_btn(NSLocalizedString(@"[C] Counter", ""), @selector(OnInsertCounterPlaceholder:), @"^C");
    NSButton *const ph_time =
        make_placeholder_btn(NSLocalizedString(@"[hms] Time", ""), @selector(OnInsertTimePlaceholder:), @"^T");

    NSBox *const vsep1 = make_vsep();

    // --- Middle column: Search & replace + Uppercase/lowercase ---
    NSTextField *const sr_hdr = make_header(NSLocalizedString(@"Search & replace", ""));
    NSTextField *const sf_lbl = make_small_label(NSLocalizedString(@"Search for:", ""), NSTextAlignmentRight);
    NSTextField *const rw_lbl = make_small_label(NSLocalizedString(@"Replace with:", ""), NSTextAlignmentRight);

    NSComboBox *const sf_cb = [[NSComboBox alloc] initWithFrame:NSZeroRect];
    sf_cb.translatesAutoresizingMaskIntoConstraints = false;
    sf_cb.toolTip = @"^S";
    sf_cb.delegate = self;
    sf_cb.target = self;
    sf_cb.action = @selector(OnSearchForChanged:);
    [sf_cb setContentHuggingPriority:251. forOrientation:NSLayoutConstraintOrientationHorizontal];
    [content addSubview:sf_cb];
    self.SearchForComboBox = sf_cb;

    NSComboBox *const rw_cb = [[NSComboBox alloc] initWithFrame:NSZeroRect];
    rw_cb.translatesAutoresizingMaskIntoConstraints = false;
    rw_cb.toolTip = @"^W";
    rw_cb.delegate = self;
    rw_cb.target = self;
    rw_cb.action = @selector(OnReplaceWithChanged:);
    [content addSubview:rw_cb];
    self.ReplaceWithComboBox = rw_cb;

    self.SearchCaseSensitive = make_small_check(@"Aa", @selector(OnSearchReplaceOptionsChanged:), @"^L", false);
    self.SearchOnlyOnce = make_small_check(@"1x", @selector(OnSearchReplaceOptionsChanged:), @"^O", false);
    self.SearchInExtension = make_small_check(@"[E]", @selector(OnSearchReplaceOptionsChanged:), nil, true);
    self.SearchWithRegExp = make_small_check(@"RegEx", @selector(OnSearchReplaceOptionsChanged:), nil, false);

    NSBox *const hsep_mid = make_hsep();

    NSTextField *const case_hdr = make_header(NSLocalizedString(@"Uppercase/lowercase", ""));
    self.CaseProcessingWithExtension = make_small_check(@"[E]", @selector(OnCaseProcessingChanged:), nil, false);

    NSPopUpButton *const case_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:false];
    case_popup.translatesAutoresizingMaskIntoConstraints = false;
    case_popup.controlSize = NSControlSizeSmall;
    case_popup.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    case_popup.toolTip = @"^U";
    case_popup.target = self;
    case_popup.action = @selector(OnCaseProcessingChanged:);
    auto add_popup_item = ^(NSPopUpButton *popup, NSString *title, NSInteger tag) {
      NSMenuItem *const it = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
      it.tag = tag;
      [popup.menu addItem:it];
    };
    add_popup_item(case_popup, NSLocalizedString(@"Unchanged", ""), 0);
    add_popup_item(case_popup, NSLocalizedString(@"UPPERCASE", ""), 1);
    add_popup_item(case_popup, NSLocalizedString(@"lowercase", ""), 2);
    add_popup_item(case_popup, NSLocalizedString(@"Capitalize Each Word", ""), 3);
    [content addSubview:case_popup];
    self.CaseProcessing = case_popup;

    NSBox *const vsep2 = make_vsep();

    // --- Right column: Define counter ---
    NSTextField *const cnt_hdr = make_header(NSLocalizedString(@"Define counter", ""));
    NSTextField *const start_lbl = make_small_label(NSLocalizedString(@"Start at:", ""), NSTextAlignmentRight);
    NSTextField *const step_lbl = make_small_label(NSLocalizedString(@"Step by:", ""), NSTextAlignmentRight);
    NSTextField *const digits_lbl = make_small_label(NSLocalizedString(@"Digits:", ""), NSTextAlignmentRight);

    auto make_num_tf = ^(int val, SEL action) {
      NSTextField *const tf = [[NSTextField alloc] initWithFrame:NSZeroRect];
      tf.translatesAutoresizingMaskIntoConstraints = false;
      tf.focusRingType = NSFocusRingTypeNone;
      tf.usesSingleLineMode = true;
      tf.continuous = true;
      tf.intValue = val;
      tf.delegate = self;
      tf.target = self;
      tf.action = action;
      [content addSubview:tf];
      return tf;
    };
    auto make_stepper = ^(int val, SEL action) {
      NSStepper *const st = [[NSStepper alloc] initWithFrame:NSZeroRect];
      st.translatesAutoresizingMaskIntoConstraints = false;
      st.minValue = -1000000.;
      st.maxValue = 1000000.;
      st.increment = 1.;
      st.intValue = val;
      st.continuous = true;
      st.target = self;
      st.action = action;
      [content addSubview:st];
      return st;
    };

    NSTextField *const start_tf = make_num_tf(m_CounterStartsAt, @selector(onCounterStartsAtTextChanged:));
    NSStepper *const start_st = make_stepper(m_CounterStartsAt, @selector(onCounterStartsAtStepperChanged:));
    NSTextField *const step_tf = make_num_tf(m_CounterStepsBy, @selector(onCounterStepsByTextChanged:));
    NSStepper *const step_st = make_stepper(m_CounterStepsBy, @selector(onCounterStepsByStepperChanged:));

    self.counterStartsAtTextField = start_tf;
    self.counterStartsAtStepper = start_st;
    self.counterStepsByTextField = step_tf;
    self.counterStepsByStepper = step_st;

    NSPopUpButton *const digits_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:false];
    digits_popup.translatesAutoresizingMaskIntoConstraints = false;
    digits_popup.target = self;
    digits_popup.action = @selector(OnCounterSettingsChanged:);
    for( NSInteger d = 1; d <= 10; ++d )
        add_popup_item(digits_popup, [NSString stringWithFormat:@"%ld", static_cast<long>(d)], d);
    [content addSubview:digits_popup];
    self.CounterDigits = digits_popup;

    // --- Preview Table ---
    NCOverlayScrollView *const scroll_view = [[NCOverlayScrollView alloc] initWithFrame:NSZeroRect];
    scroll_view.translatesAutoresizingMaskIntoConstraints = false;
    scroll_view.toolTip = @"^I";
    scroll_view.borderType = NSBezelBorder;
    scroll_view.hasVerticalScroller = true;
    scroll_view.hasHorizontalScroller = true;
    scroll_view.autohidesScrollers = true;

    NSTableView *const tv = [[NSTableView alloc] initWithFrame:NSZeroRect];
    tv.usesAlternatingRowBackgroundColors = true;
    tv.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
    tv.allowsMultipleSelection = false;
    tv.rowHeight = 17.;

    NSTableColumn *const orig_col = [[NSTableColumn alloc] initWithIdentifier:@"original"];
    orig_col.title = NSLocalizedString(@"Original", "");
    orig_col.width = 280.;
    orig_col.minWidth = 150.;
    orig_col.maxWidth = 1000.;
    orig_col.resizingMask = NSTableColumnAutoresizingMask | NSTableColumnUserResizingMask;
    [tv addTableColumn:orig_col];

    NSTableColumn *const ren_col = [[NSTableColumn alloc] initWithIdentifier:@"renamed"];
    ren_col.title = NSLocalizedString(@"Renamed", "");
    ren_col.width = 280.;
    ren_col.minWidth = 100.;
    ren_col.maxWidth = 1000.;
    ren_col.resizingMask = NSTableColumnAutoresizingMask | NSTableColumnUserResizingMask;
    [tv addTableColumn:ren_col];

    NSMenu *const ctx_menu = [[NSMenu alloc] initWithTitle:@""];
    NSMenuItem *const rm_item = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Remove Item", "")
                                                           action:@selector(onContextMenuRemoveItem:)
                                                    keyEquivalent:@""];
    rm_item.target = self;
    [ctx_menu addItem:rm_item];
    tv.menu = ctx_menu;

    scroll_view.documentView = tv;
    tv.delegate = self;
    tv.dataSource = self;
    [content addSubview:scroll_view];
    self.FilenamesTable = tv;

    // --- Bottom Buttons ---
    NSButton *const cancel_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Cancel", "")
                                                    target:self
                                                    action:@selector(OnCancel:)];
    cancel_btn.translatesAutoresizingMaskIntoConstraints = false;
    cancel_btn.bezelStyle = NSBezelStyleRounded;
    cancel_btn.keyEquivalent = @"\x1b";
    [content addSubview:cancel_btn];

    NSButton *const ok_btn = [NSButton buttonWithTitle:NSLocalizedString(@"OK", "")
                                                target:self
                                                action:@selector(OnOK:)];
    ok_btn.translatesAutoresizingMaskIntoConstraints = false;
    ok_btn.bezelStyle = NSBezelStyleRounded;
    ok_btn.keyEquivalent = @"\r";
    ok_btn.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    ok_btn.toolTip = @"\u2318\u21A9";
    [content addSubview:ok_btn];
    self.OkButton = ok_btn;

    // Key view loop
    mask_cb.nextKeyView = sf_cb;
    sf_cb.nextKeyView = rw_cb;
    rw_cb.nextKeyView = self.SearchCaseSensitive;
    self.SearchCaseSensitive.nextKeyView = self.SearchOnlyOnce;
    self.SearchOnlyOnce.nextKeyView = self.SearchInExtension;
    self.SearchInExtension.nextKeyView = self.SearchWithRegExp;
    self.SearchWithRegExp.nextKeyView = self.CaseProcessingWithExtension;
    self.CaseProcessingWithExtension.nextKeyView = case_popup;
    case_popup.nextKeyView = start_tf;
    start_tf.nextKeyView = step_tf;
    step_tf.nextKeyView = digits_popup;
    digits_popup.nextKeyView = tv;
    tv.nextKeyView = cancel_btn;
    cancel_btn.nextKeyView = ok_btn;
    ok_btn.nextKeyView = mask_cb;

    NSLayoutConstraint *const table_top_hug = [scroll_view.topAnchor constraintEqualToAnchor:case_popup.bottomAnchor
                                                                                    constant:12.];
    table_top_hug.priority = NSLayoutPriorityDefaultLow;

    [NSLayoutConstraint activateConstraints:@[
        // Left column
        [pat_hdr.topAnchor constraintEqualToAnchor:content.topAnchor constant:16.],
        [pat_hdr.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [menu_btn.leadingAnchor constraintGreaterThanOrEqualToAnchor:pat_hdr.trailingAnchor constant:6.],
        [menu_btn.trailingAnchor constraintEqualToAnchor:mask_cb.trailingAnchor],
        [menu_btn.centerYAnchor constraintEqualToAnchor:pat_hdr.centerYAnchor],
        [menu_btn.widthAnchor constraintEqualToConstant:16.],
        [menu_btn.heightAnchor constraintEqualToConstant:16.],

        [mask_cb.topAnchor constraintEqualToAnchor:pat_hdr.bottomAnchor constant:8.],
        [mask_cb.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [mask_cb.widthAnchor constraintGreaterThanOrEqualToConstant:208.],

        [ph_name.topAnchor constraintEqualToAnchor:mask_cb.bottomAnchor constant:10.],
        [ph_name.leadingAnchor constraintEqualToAnchor:mask_cb.leadingAnchor constant:6.],
        [ph_name.widthAnchor constraintGreaterThanOrEqualToConstant:92.],
        [ph_ext.leadingAnchor constraintEqualToAnchor:ph_name.trailingAnchor constant:8.],
        [ph_ext.trailingAnchor constraintEqualToAnchor:mask_cb.trailingAnchor],
        [ph_ext.centerYAnchor constraintEqualToAnchor:ph_name.centerYAnchor],
        [ph_ext.widthAnchor constraintEqualToAnchor:ph_name.widthAnchor],

        [ph_range.topAnchor constraintEqualToAnchor:ph_name.bottomAnchor constant:6.],
        [ph_range.leadingAnchor constraintEqualToAnchor:ph_name.leadingAnchor],
        [ph_range.widthAnchor constraintEqualToAnchor:ph_name.widthAnchor],
        [ph_date.leadingAnchor constraintEqualToAnchor:ph_ext.leadingAnchor],
        [ph_date.trailingAnchor constraintEqualToAnchor:ph_ext.trailingAnchor],
        [ph_date.centerYAnchor constraintEqualToAnchor:ph_range.centerYAnchor],

        [ph_counter.topAnchor constraintEqualToAnchor:ph_range.bottomAnchor constant:6.],
        [ph_counter.leadingAnchor constraintEqualToAnchor:ph_name.leadingAnchor],
        [ph_counter.widthAnchor constraintEqualToAnchor:ph_name.widthAnchor],
        [ph_time.leadingAnchor constraintEqualToAnchor:ph_ext.leadingAnchor],
        [ph_time.trailingAnchor constraintEqualToAnchor:ph_ext.trailingAnchor],
        [ph_time.centerYAnchor constraintEqualToAnchor:ph_counter.centerYAnchor],

        // Vertical separator 1
        [vsep1.topAnchor constraintEqualToAnchor:content.topAnchor constant:12.],
        [vsep1.leadingAnchor constraintEqualToAnchor:mask_cb.trailingAnchor constant:10.],
        [vsep1.bottomAnchor constraintEqualToAnchor:scroll_view.topAnchor constant:-10.],
        [vsep1.widthAnchor constraintEqualToConstant:1.],

        // Middle column
        [sr_hdr.topAnchor constraintEqualToAnchor:pat_hdr.topAnchor],
        [sr_hdr.leadingAnchor constraintEqualToAnchor:vsep1.trailingAnchor constant:10.],

        [sf_lbl.leadingAnchor constraintEqualToAnchor:sr_hdr.leadingAnchor],
        [sf_lbl.widthAnchor constraintGreaterThanOrEqualToConstant:72.],
        [sf_lbl.firstBaselineAnchor constraintEqualToAnchor:sf_cb.firstBaselineAnchor],

        [sf_cb.topAnchor constraintEqualToAnchor:sr_hdr.bottomAnchor constant:8.],
        [sf_cb.leadingAnchor constraintEqualToAnchor:sf_lbl.trailingAnchor constant:6.],
        [sf_cb.widthAnchor constraintGreaterThanOrEqualToConstant:136.],

        [rw_lbl.leadingAnchor constraintEqualToAnchor:sf_lbl.leadingAnchor],
        [rw_lbl.trailingAnchor constraintEqualToAnchor:sf_lbl.trailingAnchor],
        [rw_lbl.firstBaselineAnchor constraintEqualToAnchor:rw_cb.firstBaselineAnchor],

        [rw_cb.topAnchor constraintEqualToAnchor:sf_cb.bottomAnchor constant:6.],
        [rw_cb.leadingAnchor constraintEqualToAnchor:sf_cb.leadingAnchor],
        [rw_cb.trailingAnchor constraintEqualToAnchor:sf_cb.trailingAnchor],

        [self.SearchCaseSensitive.topAnchor constraintEqualToAnchor:rw_cb.bottomAnchor constant:8.],
        [self.SearchCaseSensitive.leadingAnchor constraintGreaterThanOrEqualToAnchor:sr_hdr.leadingAnchor],
        [self.SearchOnlyOnce.leadingAnchor constraintEqualToAnchor:self.SearchCaseSensitive.trailingAnchor constant:8.],
        [self.SearchOnlyOnce.centerYAnchor constraintEqualToAnchor:self.SearchCaseSensitive.centerYAnchor],
        [self.SearchInExtension.leadingAnchor constraintEqualToAnchor:self.SearchOnlyOnce.trailingAnchor constant:8.],
        [self.SearchInExtension.centerYAnchor constraintEqualToAnchor:self.SearchCaseSensitive.centerYAnchor],
        [self.SearchWithRegExp.leadingAnchor constraintEqualToAnchor:self.SearchInExtension.trailingAnchor constant:8.],
        [self.SearchWithRegExp.centerYAnchor constraintEqualToAnchor:self.SearchCaseSensitive.centerYAnchor],
        [self.SearchWithRegExp.trailingAnchor constraintEqualToAnchor:rw_cb.trailingAnchor],

        [hsep_mid.topAnchor constraintEqualToAnchor:self.SearchCaseSensitive.bottomAnchor constant:8.],
        [hsep_mid.leadingAnchor constraintEqualToAnchor:sr_hdr.leadingAnchor],
        [hsep_mid.trailingAnchor constraintEqualToAnchor:rw_cb.trailingAnchor],

        [case_hdr.topAnchor constraintEqualToAnchor:hsep_mid.bottomAnchor constant:6.],
        [case_hdr.leadingAnchor constraintEqualToAnchor:sr_hdr.leadingAnchor],

        [self.CaseProcessingWithExtension.leadingAnchor constraintEqualToAnchor:sr_hdr.leadingAnchor constant:8.],
        [self.CaseProcessingWithExtension.centerYAnchor constraintEqualToAnchor:case_popup.centerYAnchor],

        [case_popup.topAnchor constraintEqualToAnchor:case_hdr.bottomAnchor constant:6.],
        [case_popup.leadingAnchor constraintEqualToAnchor:self.CaseProcessingWithExtension.trailingAnchor constant:8.],
        [case_popup.trailingAnchor constraintEqualToAnchor:rw_cb.trailingAnchor],
        [case_popup.widthAnchor constraintGreaterThanOrEqualToConstant:140.],

        // Vertical separator 2
        [vsep2.topAnchor constraintEqualToAnchor:vsep1.topAnchor],
        [vsep2.leadingAnchor constraintEqualToAnchor:sf_cb.trailingAnchor constant:10.],
        [vsep2.bottomAnchor constraintEqualToAnchor:vsep1.bottomAnchor],
        [vsep2.widthAnchor constraintEqualToConstant:1.],

        // Right column
        [cnt_hdr.topAnchor constraintEqualToAnchor:pat_hdr.topAnchor],
        [cnt_hdr.leadingAnchor constraintEqualToAnchor:vsep2.trailingAnchor constant:10.],
        [cnt_hdr.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],

        [start_lbl.leadingAnchor constraintEqualToAnchor:cnt_hdr.leadingAnchor],
        [start_lbl.widthAnchor constraintGreaterThanOrEqualToConstant:52.],
        [start_lbl.firstBaselineAnchor constraintEqualToAnchor:start_tf.firstBaselineAnchor],

        [start_tf.topAnchor constraintEqualToAnchor:cnt_hdr.bottomAnchor constant:8.],
        [start_tf.leadingAnchor constraintEqualToAnchor:start_lbl.trailingAnchor constant:6.],
        [start_tf.widthAnchor constraintEqualToConstant:64.],

        [start_st.leadingAnchor constraintEqualToAnchor:start_tf.trailingAnchor constant:4.],
        [start_st.centerYAnchor constraintEqualToAnchor:start_tf.centerYAnchor],
        [start_st.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],

        [step_lbl.leadingAnchor constraintEqualToAnchor:start_lbl.leadingAnchor],
        [step_lbl.trailingAnchor constraintEqualToAnchor:start_lbl.trailingAnchor],
        [step_lbl.firstBaselineAnchor constraintEqualToAnchor:step_tf.firstBaselineAnchor],

        [step_tf.topAnchor constraintEqualToAnchor:start_tf.bottomAnchor constant:6.],
        [step_tf.leadingAnchor constraintEqualToAnchor:start_tf.leadingAnchor],
        [step_tf.trailingAnchor constraintEqualToAnchor:start_tf.trailingAnchor],

        [step_st.leadingAnchor constraintEqualToAnchor:step_tf.trailingAnchor constant:4.],
        [step_st.centerYAnchor constraintEqualToAnchor:step_tf.centerYAnchor],
        [step_st.trailingAnchor constraintEqualToAnchor:start_st.trailingAnchor],

        [digits_lbl.leadingAnchor constraintEqualToAnchor:start_lbl.leadingAnchor],
        [digits_lbl.trailingAnchor constraintEqualToAnchor:start_lbl.trailingAnchor],
        [digits_lbl.firstBaselineAnchor constraintEqualToAnchor:digits_popup.firstBaselineAnchor],

        [digits_popup.topAnchor constraintEqualToAnchor:step_tf.bottomAnchor constant:6.],
        [digits_popup.leadingAnchor constraintEqualToAnchor:start_tf.leadingAnchor],
        [digits_popup.trailingAnchor constraintEqualToAnchor:start_tf.trailingAnchor],

        // Table view
        table_top_hug,
        [scroll_view.topAnchor constraintGreaterThanOrEqualToAnchor:ph_counter.bottomAnchor constant:16.],
        [scroll_view.topAnchor constraintGreaterThanOrEqualToAnchor:case_popup.bottomAnchor constant:12.],
        [scroll_view.topAnchor constraintGreaterThanOrEqualToAnchor:digits_popup.bottomAnchor constant:16.],
        [scroll_view.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [scroll_view.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [scroll_view.heightAnchor constraintGreaterThanOrEqualToConstant:140.],

        // Bottom buttons
        [ok_btn.topAnchor constraintEqualToAnchor:scroll_view.bottomAnchor constant:16.],
        [ok_btn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [ok_btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20.],
        [ok_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],

        [cancel_btn.trailingAnchor constraintEqualToAnchor:ok_btn.leadingAnchor constant:-12.],
        [cancel_btn.centerYAnchor constraintEqualToAnchor:ok_btn.centerYAnchor],
        [cancel_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],
    ]];

    win.initialFirstResponder = mask_cb;
    self.window = win;
}

- (IBAction)onCounterStartsAtTextChanged:(id _Nullable) [[maybe_unused]] _sender
{
    m_CounterStartsAt = self.counterStartsAtTextField.intValue;
    self.counterStartsAtStepper.intValue = m_CounterStartsAt;
    [self updateRenamedFilenames];
}

- (IBAction)onCounterStartsAtStepperChanged:(id _Nullable) [[maybe_unused]] _sender
{
    m_CounterStartsAt = self.counterStartsAtStepper.intValue;
    self.counterStartsAtTextField.intValue = m_CounterStartsAt;
    [self updateRenamedFilenames];
}

- (IBAction)onCounterStepsByTextChanged:(id _Nullable) [[maybe_unused]] _sender
{
    m_CounterStepsBy = self.counterStepsByTextField.intValue;
    self.counterStepsByStepper.intValue = m_CounterStepsBy;
    [self updateRenamedFilenames];
}

- (IBAction)onCounterStepsByStepperChanged:(id _Nullable) [[maybe_unused]] _sender
{
    m_CounterStepsBy = self.counterStepsByStepper.intValue;
    self.counterStepsByTextField.intValue = m_CounterStepsBy;
    [self updateRenamedFilenames];
}

- (void)windowDidLoad
{
    [super windowDidLoad];

    // Implement this method to handle any initialization after your window controller's window has
    // been loaded from its nib file.
    [self InsertStringIntoMask:@"[N].[E]"];
    self.isValidRenaming = true;
    [self.FilenamesTable reloadData];

    [self.FilenamesTable registerForDraggedTypes:@[g_BatchRenamingDialogTableViewDataType]];

    // set up data sources for comboboxes
    if( !m_RenamePatternDataSource )
        m_RenamePatternDataSource = [NCUtilSimpleComboBoxPersistentDataSource new];
    self.FilenameMask.usesDataSource = true;
    self.FilenameMask.dataSource = m_RenamePatternDataSource;

    if( !m_SearchForDataSource )
        m_SearchForDataSource = [NCUtilSimpleComboBoxPersistentDataSource new];
    self.SearchForComboBox.usesDataSource = true;
    self.SearchForComboBox.dataSource = m_SearchForDataSource;

    if( !m_ReplaceWithDataSource )
        m_ReplaceWithDataSource = [NCUtilSimpleComboBoxPersistentDataSource new];
    self.ReplaceWithComboBox.usesDataSource = true;
    self.ReplaceWithComboBox.dataSource = m_ReplaceWithDataSource;

    NCSheetWithHotkeys *sheet = static_cast<NCSheetWithHotkeys *>(self.window);
    sheet.onCtrlA = [sheet makeActionHotkey:@selector(OnInsertMenu:)];
    sheet.onCtrlC = [sheet makeActionHotkey:@selector(OnInsertCounterPlaceholder:)];
    sheet.onCtrlD = [sheet makeActionHotkey:@selector(OnInsertDatePlaceholder:)];
    sheet.onCtrlE = [sheet makeActionHotkey:@selector(OnInsertExtensionPlaceholder:)];
    sheet.onCtrlG = [sheet makeClickHotkey:self.CounterDigits];
    sheet.onCtrlI = [sheet makeFocusHotkey:self.FilenamesTable];
    sheet.onCtrlL = [sheet makeClickHotkey:self.SearchCaseSensitive];
    sheet.onCtrlN = [sheet makeActionHotkey:@selector(OnInsertNamePlaceholder:)];
    sheet.onCtrlO = [sheet makeClickHotkey:self.SearchOnlyOnce];
    sheet.onCtrlP = [sheet makeFocusHotkey:self.FilenameMask];
    sheet.onCtrlR = [sheet makeActionHotkey:@selector(OnInsertNameRangePlaceholder:)];
    sheet.onCtrlS = [sheet makeFocusHotkey:self.SearchForComboBox];
    sheet.onCtrlT = [sheet makeActionHotkey:@selector(OnInsertTimePlaceholder:)];
    sheet.onCtrlU = [sheet makeClickHotkey:self.CaseProcessing];
    sheet.onCtrlW = [sheet makeFocusHotkey:self.ReplaceWithComboBox];
}

- (IBAction)OnCancel:(id _Nullable) [[maybe_unused]] _sender
{
    ++m_PreviewGeneration;
    m_LatestGeneration->store(m_PreviewGeneration, std::memory_order_release);
    [self.window.sheetParent endSheet:self.window returnCode:NSModalResponseStop];
}

- (void)rebuildSourceReverseMapping
{
    m_SourceReverseMapping.clear();
    m_SourceReverseMapping.reserve(m_FileInfos.size());
    for( size_t i = 0, e = m_FileInfos.size(); i != e; ++i )
        m_SourceReverseMapping.emplace(m_FileInfos[i].filename.UTF8String, i);
    m_FileInfosSnapshot.reset();
    m_SourceReverseMappingSnapshot.reset();
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *_Nonnull)tableView
{
    if( tableView == self.FilenamesTable )
        return static_cast<NSInteger>(m_FileInfos.size());
    return 0;
}

- (NSView *_Nullable)tableView:(NSTableView *_Nonnull)tableView
            viewForTableColumn:(NSTableColumn *_Nullable)tableColumn
                           row:(NSInteger)row
{
    if( tableView != self.FilenamesTable || row < 0 || static_cast<size_t>(row) >= m_FileInfos.size() )
        return nil;

    NSString *const ident = tableColumn.identifier;
    NSTextField *tf = nc::objc_cast<NSTextField>([tableView makeViewWithIdentifier:ident owner:self]);
    if( tf == nil ) {
        tf = [[NSTextField alloc] initWithFrame:NSZeroRect];
        tf.identifier = ident;
        tf.bordered = false;
        tf.editable = false;
        tf.drawsBackground = false;
        static_cast<NSTextFieldCell *>(tf.cell).lineBreakMode = NSLineBreakByTruncatingTail;
    }

    const size_t idx = static_cast<size_t>(row);
    if( [ident isEqualToString:@"original"] ) {
        tf.stringValue = m_FileInfos[idx].filename ?: @"";
        tf.textColor = NSColor.labelColor;
        return tf;
    }
    if( [ident isEqualToString:@"renamed"] ) {
        if( m_HasSyntaxError ) {
            tf.stringValue = @"<Error!>";
            tf.textColor = NSColor.systemRedColor;
        }
        else {
            tf.stringValue = idx < m_RenamedNames.size() && m_RenamedNames[idx] != nil ? m_RenamedNames[idx] : @"";
            const bool valid = idx < m_RowValid.size() ? m_RowValid[idx] : true;
            tf.textColor = valid ? NSColor.labelColor : NSColor.systemRedColor;
        }
        return tf;
    }

    return nil;
}

- (IBAction)OnFilenameMaskChanged:(id _Nullable) [[maybe_unused]] _sender
{
    [self updateRenamedFilenames];
}

- (nc::ops::BatchRenamingScheme)buildCurrentSchemeWithError:(bool *_Nullable)_out_error
{
    using namespace nc::ops;
    NSString *const filename_mask = self.FilenameMask.stringValue ? self.FilenameMask.stringValue : @"";
    NSString *const search_for = self.SearchForComboBox.stringValue ? self.SearchForComboBox.stringValue : @"";
    NSString *const replace_with = self.ReplaceWithComboBox.stringValue ? self.ReplaceWithComboBox.stringValue : @"";
    const bool search_case_sens = self.SearchCaseSensitive.state == NSControlStateValueOn;
    const bool search_once = self.SearchOnlyOnce.state == NSControlStateValueOn;
    const bool search_in_ext = self.SearchInExtension.state == NSControlStateValueOn;
    const bool search_regexp = self.SearchWithRegExp.state == NSControlStateValueOn;
    const auto ct = static_cast<BatchRenamingScheme::CaseTransform>(self.CaseProcessing.selectedTag);
    const bool ct_with_ext = self.CaseProcessingWithExtension.state == NSControlStateValueOn;

    BatchRenamingScheme br;
    br.SetReplacingOptions(search_for, replace_with, search_case_sens, search_once, search_in_ext, search_regexp);
    br.SetCaseTransform(ct, ct_with_ext);
    br.SetDefaultCounter(m_CounterStartsAt, m_CounterStepsBy, 1, static_cast<unsigned>(self.CounterDigits.selectedTag));
    const bool ok = br.BuildActionsScript(filename_mask);
    if( _out_error != nullptr )
        *_out_error = !ok;
    return br;
}

- (void)updateRenamedFilenamesSync
{
    bool syntax_error = false;
    const auto br = [self buildCurrentSchemeWithError:&syntax_error];
    const uint64_t gen = ++m_PreviewGeneration;
    m_LatestGeneration->store(gen, std::memory_order_release);

    if( syntax_error ) {
        m_HasSyntaxError = true;
        self.isValidRenaming = false;
        [self.FilenamesTable reloadData];
        return;
    }

    std::vector<NSString *> renamed_names;
    std::vector<bool> row_valid;
    bool all_valid = true;
    bool cancelled = false;
    ComputeRenamedFilenames(
        br, m_FileInfos, m_SourceReverseMapping, nullptr, gen, renamed_names, row_valid, all_valid, cancelled);

    m_HasSyntaxError = false;
    m_RenamedNames = std::move(renamed_names);
    m_RowValid = std::move(row_valid);
    self.isValidRenaming = all_valid;
    [self.FilenamesTable reloadData];
}

- (void)updateRenamedFilenames
{
    constexpr size_t g_AsyncPreviewThreshold = 500;
    if( m_FileInfos.size() <= g_AsyncPreviewThreshold ) {
        [self updateRenamedFilenamesSync];
        return;
    }

    bool syntax_error = false;
    const auto br = [self buildCurrentSchemeWithError:&syntax_error];
    const uint64_t gen = ++m_PreviewGeneration;
    m_LatestGeneration->store(gen, std::memory_order_release);

    if( syntax_error ) {
        m_HasSyntaxError = true;
        self.isValidRenaming = false;
        [self.FilenamesTable reloadData];
        return;
    }

    __weak NCOpsBatchRenamingDialog *const weak_self = self;
    const auto latest_gen = m_LatestGeneration;

    // Defer snapshotting until after the 60ms debounce so rapid typing performs zero deep copies
    // on the main thread, and reuse immutable snapshots across unchanged file lists.
    dispatch_to_main_queue_after(std::chrono::milliseconds{60}, [weak_self, latest_gen, gen, br] {
        if( latest_gen->load(std::memory_order_acquire) != gen )
            return;
        NCOpsBatchRenamingDialog *const me_main = weak_self;
        if( me_main == nil )
            return;
        if( !me_main->m_FileInfosSnapshot )
            me_main->m_FileInfosSnapshot =
                std::make_shared<const std::vector<nc::ops::BatchRenamingScheme::FileInfo>>(me_main->m_FileInfos);
        if( !me_main->m_SourceReverseMappingSnapshot )
            me_main->m_SourceReverseMappingSnapshot =
                std::make_shared<const SourceReverseMappingStorage>(me_main->m_SourceReverseMapping);
        const auto infos_snap = me_main->m_FileInfosSnapshot;
        const auto source_map_snap = me_main->m_SourceReverseMappingSnapshot;

        dispatch_to_background([weak_self, latest_gen, gen, br, infos_snap, source_map_snap] {
            if( latest_gen->load(std::memory_order_acquire) != gen )
                return;
            std::vector<NSString *> renamed_names;
            std::vector<bool> row_valid;
            bool all_valid = true;
            bool cancelled = false;
            ComputeRenamedFilenames(br,
                                    *infos_snap,
                                    *source_map_snap,
                                    latest_gen.get(),
                                    gen,
                                    renamed_names,
                                    row_valid,
                                    all_valid,
                                    cancelled);
            if( cancelled || latest_gen->load(std::memory_order_acquire) != gen )
                return;
            dispatch_to_main_queue([weak_self,
                                    latest_gen,
                                    gen,
                                    renamed_names = std::move(renamed_names),
                                    row_valid = std::move(row_valid),
                                    all_valid]() mutable {
                if( latest_gen->load(std::memory_order_acquire) != gen )
                    return;
                NCOpsBatchRenamingDialog *const me = weak_self;
                if( me == nil )
                    return;
                me->m_HasSyntaxError = false;
                me->m_RenamedNames = std::move(renamed_names);
                me->m_RowValid = std::move(row_valid);
                me.isValidRenaming = all_valid;
                [me.FilenamesTable reloadData];
            });
        });
    });
}

- (IBAction)OnInsertNamePlaceholder:(id _Nullable) [[maybe_unused]] _sender
{
    [self InsertStringIntoMask:@"[N]"];
}

- (IBAction)OnInsertNameRangePlaceholder:(id _Nullable) [[maybe_unused]] _sender
{
    using namespace nc::ops;
    auto *pc = [NCOpsBatchRenamingRangeSelectionPopover new];
    auto curr_sel = self.currentMaskSelection;
    pc.handler = ^(NSRange _range) {
      if( _range.length == 0 )
          return;
      NSString *ph = [NSString stringWithFormat:@"[N%lu-%lu]", _range.location + 1, _range.location + _range.length];
      dispatch_to_main_queue([=] { [self InsertStringIntoMask:ph withSelection:curr_sel]; });
    };
    if( self.FilenamesTable.selectedRow >= 0 ) {
        // pick the filename of the select item
        const auto index = self.FilenamesTable.selectedRow;
        pc.string = m_FileInfos[index].name;
    }
    else {
        // pick the longest filename
        const auto longest_it = std::ranges::max_element(
            m_FileInfos, [](const BatchRenamingScheme::FileInfo &lhs, const BatchRenamingScheme::FileInfo &rhs) {
                return lhs.name.length < rhs.name.length;
            });
        pc.string = longest_it->name;
    }

    m_Popover = [NSPopover new];
    m_Popover.contentViewController = pc;
    m_Popover.delegate = pc;
    m_Popover.behavior = NSPopoverBehaviorTransient;
    pc.enclosingPopover = m_Popover;
    [m_Popover showRelativeToRect:self.InsertNameRangePlaceholderButton.bounds
                           ofView:self.InsertNameRangePlaceholderButton
                    preferredEdge:NSMaxXEdge];
}

- (IBAction)OnInsertCounterPlaceholder:(id _Nullable) [[maybe_unused]] _sender
{
    [self InsertStringIntoMask:@"[C]"];
}

- (IBAction)OnInsertExtensionPlaceholder:(id _Nullable) [[maybe_unused]] _sender
{
    [self InsertStringIntoMask:@"[E]"];
}

- (IBAction)OnInsertDatePlaceholder:(id _Nullable) [[maybe_unused]] _sender
{
    [self InsertStringIntoMask:@"[YMD]"];
}

- (IBAction)OnInsertTimePlaceholder:(id _Nullable) [[maybe_unused]] _sender
{
    [self InsertStringIntoMask:@"[hms]"];
}

- (IBAction)OnInsertMenu:(id _Nullable) [[maybe_unused]] _sender
{
    const auto r = self.InsertPlaceholderMenuButton.bounds;
    [self.InsertPlaceholderMenu popUpMenuPositioningItem:nil
                                              atLocation:NSMakePoint(NSMaxX(r), NSMinY(r))
                                                  inView:self.InsertPlaceholderMenuButton];
}

- (IBAction)OnInsertPlaceholderFromMenu:(id _Nullable)sender
{
    if( auto item = nc::objc_cast<NSMenuItem>(sender) ) {
        if( g_BatchRenamingDialogInsertSnippets.contains(item.tag) )
            [self InsertStringIntoMask:g_BatchRenamingDialogInsertSnippets.at(item.tag)];
    }
}

- (IBAction)OnSearchForChanged:(id _Nullable) [[maybe_unused]] _sender
{
    [self updateRenamedFilenames];
}

- (IBAction)OnReplaceWithChanged:(id _Nullable) [[maybe_unused]] _sender
{
    [self updateRenamedFilenames];
}

- (IBAction)OnSearchReplaceOptionsChanged:(id _Nullable) [[maybe_unused]] _sender
{
    [self updateRenamedFilenames];
}

- (IBAction)OnCaseProcessingChanged:(id _Nullable) [[maybe_unused]] _sender
{
    [self updateRenamedFilenames];
}

- (IBAction)OnCounterSettingsChanged:(id _Nullable) [[maybe_unused]] _sender
{
    [self updateRenamedFilenames];
}

- (NSRange)currentMaskSelection
{
    if( self.FilenameMask.currentEditor )
        return self.FilenameMask.currentEditor.selectedRange;
    else
        return NSMakeRange(NSNotFound, 0);
}

- (void)InsertStringIntoMask:(NSString *_Nonnull)_str
{
    NSString *current_mask = self.FilenameMask.stringValue ? self.FilenameMask.stringValue : @"";
    if( self.FilenameMask.currentEditor ) {
        NSRange range = self.FilenameMask.currentEditor.selectedRange;
        current_mask = [current_mask stringByReplacingCharactersInRange:range withString:_str];
    }
    else
        current_mask = [current_mask stringByAppendingString:_str];

    [self SetNewMask:current_mask];
}

- (void)InsertStringIntoMask:(NSString *_Nonnull)_str withSelection:(NSRange)_r
{
    NSString *current_mask = self.FilenameMask.stringValue ? self.FilenameMask.stringValue : @"";
    if( _r.location != NSNotFound )
        current_mask = [current_mask stringByReplacingCharactersInRange:_r withString:_str];
    else
        current_mask = [current_mask stringByAppendingString:_str];

    [self SetNewMask:current_mask];
}

- (void)SetNewMask:(NSString *_Nonnull)_str
{
    [self.FilenameMask.undoManager registerUndoWithTarget:self
                                                 selector:@selector(SetNewMask:)
                                                   object:self.FilenameMask.stringValue];

    self.FilenameMask.stringValue = _str;
    [self OnFilenameMaskChanged:self.FilenameMask];
}

- (void)controlTextDidChange:(NSNotification *_Nonnull)notification
{
    if( nc::objc_cast<NSTextField>(notification.object) == self.FilenameMask )
        [self OnFilenameMaskChanged:self.FilenameMask];
    else if( nc::objc_cast<NSTextField>(notification.object) == self.ReplaceWithComboBox )
        [self OnReplaceWithChanged:self.ReplaceWithComboBox];
    else if( nc::objc_cast<NSTextField>(notification.object) == self.SearchForComboBox )
        [self OnSearchForChanged:self.SearchForComboBox];
    else if( nc::objc_cast<NSTextField>(notification.object) == self.counterStartsAtTextField )
        [self onCounterStartsAtTextChanged:self.counterStartsAtTextField];
    else if( nc::objc_cast<NSTextField>(notification.object) == self.counterStepsByTextField )
        [self onCounterStepsByTextChanged:self.counterStepsByTextField];
    else
        [self updateRenamedFilenames];
}

- (NSDragOperation)tableView:(NSTableView *_Nonnull) [[maybe_unused]] aTableView
                validateDrop:(id<NSDraggingInfo> _Nonnull) [[maybe_unused]] info
                 proposedRow:(NSInteger) [[maybe_unused]] row
       proposedDropOperation:(NSTableViewDropOperation)operation
{
    return operation == NSTableViewDropOn ? NSDragOperationNone : NSDragOperationMove;
}

- (nullable id<NSPasteboardWriting>)tableView:(NSTableView *_Nonnull)_table_view pasteboardWriterForRow:(NSInteger)_row
{
    auto data = [NSKeyedArchiver archivedDataWithRootObject:[NSNumber numberWithInteger:_row]
                                      requiringSecureCoding:false
                                                      error:nil];
    NSPasteboardItem *pbitem = [[NSPasteboardItem alloc] init];
    [pbitem setData:data forType:g_BatchRenamingDialogTableViewDataType];
    return pbitem;
}

- (BOOL)tableView:(NSTableView *_Nonnull) [[maybe_unused]] aTableView
       acceptDrop:(id<NSDraggingInfo> _Nonnull)info
              row:(NSInteger)drag_to
    dropOperation:(NSTableViewDropOperation) [[maybe_unused]] operation
{
    NSData *data = [info.draggingPasteboard dataForType:g_BatchRenamingDialogTableViewDataType];
    NSNumber *ind = [NSKeyedUnarchiver unarchivedObjectOfClass:NSNumber.class fromData:data error:nil];
    NSInteger drag_from = ind.integerValue;

    if( drag_to == drag_from ||    // same index, above
        drag_to == drag_from + 1 ) // same index, below
        return false;

    if( drag_from < drag_to )
        drag_to--;
    if( drag_to >= static_cast<int>(m_FileInfos.size()) || drag_from >= static_cast<int>(m_FileInfos.size()) )
        return false;

    // don't forget to swap items in ALL containers!
    ++m_PreviewGeneration;
    m_LatestGeneration->store(m_PreviewGeneration, std::memory_order_release);
    std::swap(m_FileInfos[drag_to], m_FileInfos[drag_from]);
    std::swap(m_RenamedNames[drag_to], m_RenamedNames[drag_from]);
    std::swap(m_RowValid[drag_to], m_RowValid[drag_from]);
    std::swap(m_ResultSource[drag_to], m_ResultSource[drag_from]);
    [self rebuildSourceReverseMapping];

    [self.FilenamesTable reloadData];

    dispatch_to_main_queue([=] { [self updateRenamedFilenames]; });

    return true;
}

- (void)buildResultDestinations
{
    m_ResultDestination.clear();
    m_ResultDestination.reserve(m_FileInfos.size());
    for( size_t i = 0, e = m_FileInfos.size(); i != e; ++i )
        m_ResultDestination.emplace_back(m_FileInfos[i].item.Directory() +
                                         (i < m_RenamedNames.size() && m_RenamedNames[i] != nil
                                              ? m_RenamedNames[i].fileSystemRepresentationSafe
                                              : std::string{}));
}

- (IBAction)OnOK:(id _Nullable) [[maybe_unused]] _sender
{
    [self updateRenamedFilenamesSync];
    if( !m_IsValidRenaming )
        return;
    [self buildResultDestinations];

    [m_RenamePatternDataSource reportEnteredItem:self.FilenameMask.stringValue];
    [m_SearchForDataSource reportEnteredItem:self.SearchForComboBox.stringValue];
    [m_ReplaceWithDataSource reportEnteredItem:self.ReplaceWithComboBox.stringValue];

    [self.window.sheetParent endSheet:self.window returnCode:NSModalResponseOK];
}

- (void)keyDown:(NSEvent *_Nonnull)event
{
    if( event.type == NSEventTypeKeyDown && event.keyCode == kVK_Delete &&
        self.window.firstResponder == self.FilenamesTable && self.FilenamesTable.selectedRow != -1 ) {
        [self removeItemAtIndex:static_cast<int>(self.FilenamesTable.selectedRow)];
        return;
    }

    [super keyDown:event];
    return;
}

- (BOOL)validateMenuItem:(NSMenuItem *_Nonnull)item
{
    if( item.menu == self.FilenamesTable.menu ) {
        auto clicked_row = self.FilenamesTable.clickedRow;
        return clicked_row >= 0 && clicked_row < self.FilenamesTable.numberOfRows;
    }

    return true;
}

- (void)removeItemAtIndex:(size_t)_index
{
    using namespace nc::ops;
    assert(_index < m_FileInfos.size());
    if( _index == 0 && m_FileInfos.size() == 1 ) {
        NCAlert *const alert = [[NCAlert alloc] init];
        [alert setMessageText:localizable::BatchRenamingCantRemoveLastItemMessage()];
        [alert runModal];
        return;
    }

    // don't forget to erase items in ALL containers!
    ++m_PreviewGeneration;
    m_LatestGeneration->store(m_PreviewGeneration, std::memory_order_release);
    m_FileInfos.erase(std::next(m_FileInfos.begin(), _index));
    m_RenamedNames.erase(std::next(m_RenamedNames.begin(), _index));
    m_RowValid.erase(std::next(m_RowValid.begin(), _index));
    m_ResultSource.erase(std::next(m_ResultSource.begin(), _index));
    [self rebuildSourceReverseMapping];

    [self.FilenamesTable reloadData];

    if( _index < static_cast<size_t>(self.FilenamesTable.numberOfRows) )
        [self.FilenamesTable selectRowIndexes:[NSIndexSet indexSetWithIndex:_index] byExtendingSelection:false];
    else if( self.FilenamesTable.numberOfRows > 0 )
        [self.FilenamesTable selectRowIndexes:[NSIndexSet indexSetWithIndex:self.FilenamesTable.numberOfRows - 1]
                         byExtendingSelection:false];

    dispatch_to_main_queue([=] { [self updateRenamedFilenames]; });
}

- (IBAction)onContextMenuRemoveItem:(id _Nullable) [[maybe_unused]] _sender
{
    auto clicked_row = self.FilenamesTable.clickedRow;
    if( clicked_row < 0 || clicked_row >= self.FilenamesTable.numberOfRows )
        return;

    [self removeItemAtIndex:static_cast<int>(clicked_row)];
}

@end
