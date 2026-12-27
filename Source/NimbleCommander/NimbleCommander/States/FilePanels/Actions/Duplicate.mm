// Copyright (C) 2017-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Duplicate.h"
#include "../PanelController.h"
#include <VFS/VFS.h>
#include <Base/CFStackAllocator.h>
#include <Panel/PanelData.h>
#include "../PanelView.h"
#include "../PanelAux.h"
#include "../MainWindowFilePanelState.h"
#include "../../MainWindowController.h"
#include <Operations/Copying.h>
#include <NimbleCommander/Core/Alert.h>
#include <unordered_set>
#include <Base/dispatch_cpp.h>
#include <Config/Config.h>
#include "Helpers.h"
#include <ankerl/unordered_dense.h>
#include <fmt/format.h>

namespace nc::panel::actions {

using namespace std::literals;

[[clang::no_destroy]] static const auto g_Suffix = "copy"s; // TODO: localize
static const auto g_DeselectConfigFlag = "filePanel.general.deselectItemsAfterFileOperations";
static constexpr size_t g_DuplicateManyItemsConfirmThreshold = 100;
static constexpr size_t g_DuplicateSequentialThreshold = 16;

static ankerl::unordered_dense::set<std::string> ExtractFilenames(const VFSListing &_listing);
static std::string ProduceFormCLowercase(std::string_view _string);
static std::string FindFreeFilenameToDuplicateIn(const VFSListingItem &_item,
                                                 const ankerl::unordered_dense::set<std::string> &_filenames);
static void CommonPerform(PanelController *_target, const std::vector<VFSListingItem> &_items, bool _add_deselector);

Duplicate::Duplicate(nc::config::Config &_config) : m_Config(_config)
{
}

bool Duplicate::Predicate(PanelController *_target) const
{
    if( !_target.isUniform )
        return false;

    if( !_target.vfs->IsWritable() )
        return false;

    const auto i = _target.view.item;
    if( !i )
        return false;

    return !i.IsDotDot() || _target.data.Stats().selected_entries_amount > 0;
}

struct DuplicateEntry {
    VFSListingItem item;
    std::string target_name;
};

struct DuplicateSequentialRunner : std::enable_shared_from_this<DuplicateSequentialRunner> {
    __weak PanelController *panel = nil;
    std::vector<DuplicateEntry> entries;
    size_t next_index = 0;
    bool add_deselector = false;

    void StartNext()
    {
        dispatch_assert_main_queue();
        PanelController *const target = panel;
        if( target == nil || next_index >= entries.size() ) {
            if( target != nil )
                [target hintAboutFilesystemChange];
            return;
        }

        const bool is_first = (next_index == 0);
        const auto entry = entries[next_index++];
        const auto options = MakeDefaultFileCopyOptions();
        const auto op = std::make_shared<ops::Copying>(std::vector<VFSListingItem>{entry.item},
                                                       entry.item.Directory() + entry.target_name,
                                                       entry.item.Host(),
                                                       options);

        if( is_first ) {
            __weak PanelController *weak_panel = target;
            std::string first_name = entry.target_name;
            op->ObserveUnticketed(ops::Operation::NotifyAboutCompletion,
                                  [weak_panel, first_name = std::move(first_name)] {
                                      dispatch_to_main_queue([weak_panel, first_name] {
                                          if( PanelController *const p = weak_panel ) {
                                              [p hintAboutFilesystemChange];
                                              DelayedFocusing req;
                                              req.filename = first_name;
                                              req.timeout = std::chrono::seconds{1};
                                              [p scheduleDelayedFocusing:req];
                                          }
                                      });
                                  });
        }

        if( add_deselector ) {
            const auto deselector = std::make_shared<const DeselectorViaOpNotification>(target);
            op->SetItemStatusCallback([deselector](nc::ops::ItemStateReport _report) { deselector->Handle(_report); });
        }

        const auto self_ptr = shared_from_this();
        const std::weak_ptr<ops::Copying> weak_op = op;
        op->ObserveUnticketed(ops::Operation::NotifyAboutFinish, [self_ptr, weak_op] {
            const auto finished_op = weak_op.lock();
            const bool stopped = finished_op && finished_op->State() == ops::OperationState::Stopped;
            dispatch_to_main_queue([self_ptr, stopped] {
                if( stopped ) {
                    if( PanelController *const target = self_ptr->panel )
                        [target hintAboutFilesystemChange];
                    return;
                }
                self_ptr->StartNext();
            });
        });

        [target.mainWindowController enqueueOperation:op];
    }
};

static bool ConfirmDuplicatingManyItems(size_t _count)
{
    if( _count <= g_DuplicateManyItemsConfirmThreshold )
        return true;
    NCAlert *const alert = [[NCAlert alloc] init];
    alert.messageText = [NSString
        stringWithFormat:NSLocalizedString(@"Are you sure you want to duplicate %zu items?",
                                           "Confirmation dialog title when duplicating many selected items at once"),
                         _count];
    alert.informativeText =
        NSLocalizedString(@"Duplicating a large number of items may take a while and consume significant disk space.",
                          "Confirmation dialog body when duplicating many selected items at once");
    [alert addButtonWithTitle:NSLocalizedString(@"Duplicate", "Confirm button when duplicating many items")];
    [alert addButtonWithTitle:NSLocalizedString(@"Cancel", "")];
    return [alert runModal] == NSAlertFirstButtonReturn;
}

static void CommonPerform(PanelController *_target, const std::vector<VFSListingItem> &_items, bool _add_deselector)
{
    if( _items.empty() )
        return;

    if( !ConfirmDuplicatingManyItems(_items.size()) )
        return;

    if( _items.size() > g_DuplicateSequentialThreshold || _target.data.Listing().Count() > 5000 ) {
        // Compute target duplicate names off the main thread and chain Copying operations one at
        // a time so OperationPool is never flooded with tens of thousands of simultaneous ops.
        const auto listing = _target.data.ListingPtr();
        auto items_copy = _items;
        __weak PanelController *weak_panel = _target;
        dispatch_to_background([listing, items = std::move(items_copy), weak_panel, _add_deselector] {
            auto directory_filenames = ExtractFilenames(*listing);
            std::vector<DuplicateEntry> planned;
            planned.reserve(items.size());
            for( const auto &item : items ) {
                const auto duplicate = FindFreeFilenameToDuplicateIn(item, directory_filenames);
                if( duplicate.empty() )
                    break;
                directory_filenames.emplace(ProduceFormCLowercase(duplicate));
                planned.push_back(DuplicateEntry{.item = item, .target_name = duplicate});
            }
            if( planned.empty() )
                return;
            dispatch_to_main_queue([weak_panel, planned = std::move(planned), _add_deselector]() mutable {
                if( weak_panel == nil )
                    return;
                auto runner = std::make_shared<DuplicateSequentialRunner>();
                runner->panel = weak_panel;
                runner->entries = std::move(planned);
                runner->add_deselector = _add_deselector;
                runner->StartNext();
            });
        });
        return;
    }

    auto directory_filenames = ExtractFilenames(_target.data.Listing());

    for( const auto &item : _items ) {
        const auto duplicate = FindFreeFilenameToDuplicateIn(item, directory_filenames);
        if( duplicate.empty() )
            return;
        directory_filenames.emplace(ProduceFormCLowercase(duplicate));

        const auto options = MakeDefaultFileCopyOptions();

        const auto op = std::make_shared<ops::Copying>(
            std::vector<VFSListingItem>{item}, item.Directory() + duplicate, item.Host(), options);

        if( &item == &_items.front() ) {
            __weak PanelController *weak_panel = _target;
            auto finish_handler = [weak_panel, duplicate] {
                dispatch_to_main_queue([weak_panel, duplicate] {
                    if( PanelController *const panel = weak_panel ) {
                        [panel hintAboutFilesystemChange];
                        nc::panel::DelayedFocusing req;
                        req.filename = duplicate;
                        req.timeout = std::chrono::seconds{1};
                        [panel scheduleDelayedFocusing:req];
                    }
                });
            };
            op->ObserveUnticketed(ops::Operation::NotifyAboutCompletion, std::move(finish_handler));
        }

        if( _add_deselector ) {
            const auto deselector = std::make_shared<const DeselectorViaOpNotification>(_target);
            op->SetItemStatusCallback([deselector](nc::ops::ItemStateReport _report) { deselector->Handle(_report); });
        }

        [_target.mainWindowController enqueueOperation:op];
    }
}

void Duplicate::Perform(PanelController *_target, id /*_sender*/) const
{
    CommonPerform(_target, _target.selectedEntriesOrFocusedEntry, m_Config.GetBool(g_DeselectConfigFlag));
}

context::Duplicate::Duplicate(nc::config::Config &_config, const std::vector<VFSListingItem> &_items)
    : m_Config(_config), m_Items(_items)
{
}

bool context::Duplicate::Predicate(PanelController *_target) const
{
    if( !_target.isUniform )
        return false;

    return _target.vfs->IsWritable();
}

void context::Duplicate::Perform(PanelController *_target, id /*_sender*/) const
{
    CommonPerform(_target, m_Items, m_Config.GetBool(g_DeselectConfigFlag));
}

static std::pair<int, std::string> ExtractExistingDuplicateInfo(const std::string &_filename)
{
    const auto suffix_pos = _filename.rfind(g_Suffix);
    if( suffix_pos == std::string::npos )
        return {-1, {}};

    if( suffix_pos + g_Suffix.length() >= _filename.length() - 1 )
        return {1, _filename.substr(0, suffix_pos + g_Suffix.length())};

    try {
        const auto index = stoi(_filename.substr(suffix_pos + g_Suffix.length()));
        return {index, _filename.substr(0, suffix_pos + g_Suffix.length())};
    } catch( ... ) {
        return {-1, {}};
    }
}

static std::string FindFreeFilenameToDuplicateIn(const VFSListingItem &_item,
                                                 const ankerl::unordered_dense::set<std::string> &_filenames)
{
    const auto max_duplicates = 100;
    const auto filename = _item.FilenameWithoutExt();
    const auto extension = _item.HasExtension() ? "."s + _item.Extension() : ""s;
    const auto [duplicate_index, filename_wo_index] = ExtractExistingDuplicateInfo(filename);

    if( duplicate_index < 0 )
        for( int i = 1; i < max_duplicates; ++i ) {
            const auto target =
                fmt::format("{} {}{}{}", filename, g_Suffix, (i == 1 ? ""s : " "s + std::to_string(i)), extension);
            if( !_filenames.contains(ProduceFormCLowercase(target)) )
                return target;
        }
    else
        for( int i = duplicate_index + 1; i < max_duplicates; ++i ) {
            const auto target = fmt::format("{} {}{}", filename_wo_index, i, extension);
            if( !_filenames.contains(ProduceFormCLowercase(target)) )
                return target;
        }

    return "";
}

static ankerl::unordered_dense::set<std::string> ExtractFilenames(const VFSListing &_listing)
{
    ankerl::unordered_dense::set<std::string> filenames;
    filenames.reserve(_listing.Count());
    for( int i = 0, e = _listing.Count(); i != e; ++i )
        filenames.emplace(ProduceFormCLowercase(_listing.Filename(i)));
    return filenames;
}

static std::string ProduceFormCLowercase(std::string_view _string)
{
    bool is_ascii = true;
    for( const unsigned char ch : _string ) {
        if( ch >= 0x80 ) {
            is_ascii = false;
            break;
        }
    }
    if( is_ascii ) {
        std::string out(_string);
        for( char &ch : out ) {
            if( ch >= 'A' && ch <= 'Z' )
                ch = static_cast<char>(ch + ('a' - 'A'));
        }
        return out;
    }

    const base::CFStackAllocator allocator;

    CFStringRef original = CFStringCreateWithBytesNoCopy(allocator,
                                                         reinterpret_cast<const UInt8 *>(_string.data()),
                                                         _string.length(),
                                                         kCFStringEncodingUTF8,
                                                         false,
                                                         kCFAllocatorNull);

    if( !original )
        return "";

    CFMutableStringRef mutable_string = CFStringCreateMutableCopy(allocator, 0, original);
    CFRelease(original);
    if( !mutable_string )
        return "";

    CFStringLowercase(mutable_string, nullptr);
    CFStringNormalize(mutable_string, kCFStringNormalizationFormC);

    char utf8[MAXPATHLEN];
    long used = 0;
    CFStringGetBytes(mutable_string,
                     CFRangeMake(0, CFStringGetLength(mutable_string)),
                     kCFStringEncodingUTF8,
                     0,
                     false,
                     reinterpret_cast<UInt8 *>(utf8),
                     MAXPATHLEN - 1,
                     &used);
    utf8[used] = 0;

    CFRelease(mutable_string);
    return utf8;
}

} // namespace nc::panel::actions
