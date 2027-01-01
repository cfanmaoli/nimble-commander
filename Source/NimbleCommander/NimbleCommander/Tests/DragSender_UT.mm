// Copyright (C) 2019-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <NimbleCommander/Core/LaunchServices.h>
#include <NimbleCommander/States/FilePanels/Actions/CopyFilePaths.h>
#include <NimbleCommander/States/FilePanels/DragReceiver.h>
#include <NimbleCommander/States/FilePanels/DragSender.h>
#include <NimbleCommander/States/FilePanels/FilesDraggingSource.h>
#include <VFS/VFS.h>
#include <VFS/Native.h>
#include <VFS/VFSListingInput.h>
#include <Utility/FSEventsFileUpdateImpl.h>
#include <Utility/NativeFSManagerImpl.h>
#include <Panel/PanelData.h>
#include <Panel/PanelDataSelection.h>
#include <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <filesystem>
#include <fstream>
#include <sys/dirent.h>
#include <sys/stat.h>

using namespace nc;
using namespace nc::base;
using namespace nc::panel;

namespace {

struct DragTestNativeEnv {
    std::shared_ptr<nc::utility::FSEventsFileUpdate> fsevents;
    std::shared_ptr<nc::utility::NativeFSManager> fs_man;
    std::shared_ptr<nc::vfs::NativeHost> host;
};

const DragTestNativeEnv &NativeEnv()
{
    [[clang::no_destroy]] static const auto env = [] {
        auto e = std::make_unique<DragTestNativeEnv>();
        e->fsevents = std::make_shared<nc::utility::FSEventsFileUpdateImpl>();
        e->fs_man = std::make_shared<nc::utility::NativeFSManagerImpl>();
        e->host = std::make_shared<nc::vfs::NativeHost>(*e->fs_man, *e->fsevents);
        return e;
    }();
    return *env;
}

VFSListingPtr ProduceListing(const std::string &_directory,
                             const VFSHostPtr &_host,
                             const std::vector<std::pair<std::string, bool>> &_entries)
{
    vfs::ListingInput l;
    l.directories.reset(variable_container<>::type::common);
    l.directories[0] = _directory;
    l.hosts.reset(variable_container<>::type::common);
    l.hosts[0] = _host;

    for( const auto &[name, is_dir] : _entries ) {
        l.filenames.emplace_back(name);
        l.unix_modes.emplace_back(is_dir ? (S_IFDIR | 0755) : (S_IFREG | 0644));
        l.unix_types.emplace_back(is_dir ? DT_DIR : DT_REG);
    }

    return VFSListing::Build(std::move(l));
}

} // namespace

@interface DragReceiverTestPanelStub : NSObject
- (instancetype)initWithDirectory:(std::string)_dir
                             host:(VFSHostPtr)_host
                          uniform:(bool)_uniform
                          entries:(const std::vector<std::pair<std::string, bool>> &)_entries;
@property(nonatomic, readonly) const nc::panel::data::Model &data;
@property(nonatomic, readonly) bool isUniform;
@property(nonatomic, readonly) const VFSHostPtr &vfs;
@property(nonatomic, readonly) std::string currentDirectoryPath;
@end

@implementation DragReceiverTestPanelStub {
    nc::panel::data::Model m_Data;
    VFSHostPtr m_Host;
    std::string m_Directory;
    bool m_Uniform;
}

- (instancetype)initWithDirectory:(std::string)_dir
                             host:(VFSHostPtr)_host
                          uniform:(bool)_uniform
                          entries:(const std::vector<std::pair<std::string, bool>> &)_entries
{
    self = [super init];
    if( self ) {
        m_Directory = std::move(_dir);
        m_Host = std::move(_host);
        m_Uniform = _uniform;
        auto listing = ProduceListing(m_Directory, m_Host, _entries);
        m_Data.Load(listing,
                    _uniform ? nc::panel::data::Model::PanelType::Directory
                             : nc::panel::data::Model::PanelType::Temporary);
    }
    return self;
}

- (const nc::panel::data::Model &)data
{
    return m_Data;
}

- (bool)isUniform
{
    return m_Uniform;
}

- (const VFSHostPtr &)vfs
{
    return m_Host;
}

- (std::string)currentDirectoryPath
{
    return m_Directory;
}

@end

@interface DragReceiverTestPasteboard : NSObject
- (instancetype)initWithTypes:(NSArray<NSPasteboardType> *)_types urls:(NSArray<NSURL *> *)_urls;
@property(nonatomic, readonly, copy) NSArray<NSPasteboardType> *types;
- (NSArray *)readObjectsForClasses:(NSArray<Class> *)_class_array
                           options:(NSDictionary<NSPasteboardReadingOptionKey, id> *)_options;
@end

@implementation DragReceiverTestPasteboard {
    NSArray<NSPasteboardType> *m_Types;
    NSArray<NSURL *> *m_URLs;
}

- (instancetype)initWithTypes:(NSArray<NSPasteboardType> *)_types urls:(NSArray<NSURL *> *)_urls
{
    self = [super init];
    if( self ) {
        m_Types = [_types copy];
        m_URLs = [_urls copy];
    }
    return self;
}

- (NSArray<NSPasteboardType> *)types
{
    return m_Types;
}

- (NSArray *)readObjectsForClasses:(NSArray<Class> *) [[maybe_unused]] _class_array
                           options:(NSDictionary<NSPasteboardReadingOptionKey, id> *) [[maybe_unused]] _options
{
    return m_URLs;
}

@end

@interface DragReceiverTestDraggingInfo : NSObject
@property(nonatomic) NSDragOperation draggingSourceOperationMask;
@property(nonatomic, strong) id draggingSource;
@property(nonatomic, strong) NSPasteboard *draggingPasteboard;
@property(nonatomic) NSInteger numberOfValidItemsForDrop;
@property(nonatomic) NSDraggingFormation draggingFormation;
@end

@implementation DragReceiverTestDraggingInfo
@synthesize draggingSourceOperationMask;
@synthesize draggingSource;
@synthesize draggingPasteboard;
@synthesize numberOfValidItemsForDrop;
@synthesize draggingFormation;
@end

static PanelController *AsPanel(id _obj)
{
    return _obj;
}

static id<NSDraggingInfo> AsDragInfo(id _obj)
{
    return _obj;
}

static NSPasteboard *AsPasteboard(id _obj)
{
    return _obj;
}

static NSDraggingSession *AsDraggingSession(id _obj)
{
    return _obj;
}

static VFSListingPtr ProduceDummyListing(const std::vector<std::string> &_filenames)
{
    vfs::ListingInput l;

    l.directories.reset(variable_container<>::type::common);
    l.directories[0] = "/";

    l.hosts.reset(variable_container<>::type::common);
    l.hosts[0] = VFSHost::DummyHost();

    for( auto &i : _filenames ) {
        l.filenames.emplace_back(i);
        l.unix_modes.emplace_back(0);
        l.unix_types.emplace_back(0);
    }

    return VFSListing::Build(std::move(l));
}

TEST_CASE("DragSender::ComposeItemsForDragging")
{
    { // empty
        data::Model data;
        data.Load(ProduceDummyListing({}), data::Model::PanelType::Directory);
        const auto items = DragSender::Impl::ComposeItemsForDragging(-1, data);
        CHECK(items.empty());
    }
    { // attempting to drag ".."
        data::Model data;
        data.Load(ProduceDummyListing({"..", "a"}), data::Model::PanelType::Directory);
        const auto items = DragSender::Impl::ComposeItemsForDragging(0, data);
        CHECK(items.empty());
    }
    { // dragging a single non-selected item
        data::Model data;
        data.Load(ProduceDummyListing({"..", "a", "b"}), data::Model::PanelType::Directory);
        auto items1 = DragSender::Impl::ComposeItemsForDragging(1, data);
        REQUIRE(items1.size() == 1);
        CHECK(items1[0].Filename() == "a");
        auto items2 = DragSender::Impl::ComposeItemsForDragging(2, data);
        REQUIRE(items2.size() == 1);
        CHECK(items2[0].Filename() == "b");
    }
    { // dragging two selected items
        data::Model data;
        data.Load(ProduceDummyListing({"..", "a", "b"}), data::Model::PanelType::Directory);
        data.CustomFlagsSelectSorted(data::SelectionBuilder{data}.SelectionByMask(utility::FileMask("*")));
        auto items1 = DragSender::Impl::ComposeItemsForDragging(1, data);
        REQUIRE(items1.size() == 2);
        CHECK(items1[0].Filename() == "a");
        CHECK(items1[1].Filename() == "b");
        auto items2 = DragSender::Impl::ComposeItemsForDragging(2, data);
        REQUIRE(items2.size() == 2);
        CHECK(items2[0].Filename() == "a");
        CHECK(items2[1].Filename() == "b");
    }
    { // dragging two selected items of three
        data::Model data;
        data.Load(ProduceDummyListing({"..", "a", "b", "c"}), data::Model::PanelType::Directory);
        data.CustomFlagsSelectSorted(1, true);
        data.CustomFlagsSelectSorted(2, true);
        auto items1 = DragSender::Impl::ComposeItemsForDragging(1, data);
        REQUIRE(items1.size() == 2);
        CHECK(items1[0].Filename() == "a");
        CHECK(items1[1].Filename() == "b");

        auto items2 = DragSender::Impl::ComposeItemsForDragging(3, data);
        REQUIRE(items2.size() == 1);
        CHECK(items2[0].Filename() == "c");
    }
    { // dragging two selected items according to the sort method
        data::Model data;
        data.Load(ProduceDummyListing({"..", "b", "a"}), data::Model::PanelType::Directory);
        data.CustomFlagsSelectSorted(data::SelectionBuilder{data}.SelectionByMask(utility::FileMask("*")));
        auto items1 = DragSender::Impl::ComposeItemsForDragging(1, data);
        REQUIRE(items1.size() == 2);
        CHECK(items1[0].Filename() == "a");
        CHECK(items1[1].Filename() == "b");
        auto items2 = DragSender::Impl::ComposeItemsForDragging(2, data);
        REQUIRE(items2.size() == 2);
        CHECK(items2[0].Filename() == "a");
        CHECK(items2[1].Filename() == "b");

        data::SortMode new_sort;
        new_sort.sort = data::SortMode::SortByNameRev;
        data.SetSortMode(new_sort);
        auto items3 = DragSender::Impl::ComposeItemsForDragging(2, data);
        REQUIRE(items3.size() == 2);
        CHECK(items3[0].Filename() == "b");
        CHECK(items3[1].Filename() == "a");
    }
}

TEST_CASE("DragReceiver::ShouldShieldSubfolders")
{
    CHECK_FALSE(DragReceiver::ShouldShieldSubfolders(0));
    CHECK_FALSE(DragReceiver::ShouldShieldSubfolders(NSEventModifierFlagOption));
    CHECK_FALSE(DragReceiver::ShouldShieldSubfolders(NSEventModifierFlagCommand));
    CHECK_FALSE(DragReceiver::ShouldShieldSubfolders(NSEventModifierFlagControl));
    CHECK_FALSE(DragReceiver::ShouldShieldSubfolders(NSEventModifierFlagOption | NSEventModifierFlagCommand));

    CHECK(DragReceiver::ShouldShieldSubfolders(NSEventModifierFlagShift));
    CHECK(DragReceiver::ShouldShieldSubfolders(NSEventModifierFlagShift | NSEventModifierFlagOption));
    CHECK(DragReceiver::ShouldShieldSubfolders(NSEventModifierFlagShift | NSEventModifierFlagCommand));
    CHECK(DragReceiver::ShouldShieldSubfolders(NSEventModifierFlagShift | NSEventModifierFlagCommand |
                                               NSEventModifierFlagOption));
}

TEST_CASE("DragReceiver subfolder shield mode")
{
    const auto &env = NativeEnv();
    const TempTestDir tmp;
    const auto src_dir = tmp.directory / "src";
    const auto dst_dir = tmp.directory / "dst";
    const auto sub_dir = dst_dir / "subfolder";
    std::filesystem::create_directories(src_dir);
    std::filesystem::create_directories(sub_dir);
    {
        std::ofstream(src_dir / "file.txt") << "payload";
        std::ofstream(dst_dir / "existing.txt") << "dest";
    }

    const std::string src_dir_str = src_dir.string() + "/";
    const std::string dst_dir_str = dst_dir.string() + "/";

    auto *const src_panel = [[DragReceiverTestPanelStub alloc] initWithDirectory:src_dir_str
                                                                            host:env.host
                                                                         uniform:true
                                                                         entries:{{"..", true}, {"file.txt", false}}];
    auto *const dst_panel = [[DragReceiverTestPanelStub alloc]
        initWithDirectory:dst_dir_str
                     host:env.host
                  uniform:true
                  entries:{{"..", true}, {"subfolder", true}, {"existing.txt", false}}];

    const int dotdot_idx = dst_panel.data.SortedIndexForName("..");
    const int subfolder_idx = dst_panel.data.SortedIndexForName("subfolder");
    const int regular_file_idx = dst_panel.data.SortedIndexForName("existing.txt");
    REQUIRE(dotdot_idx >= 0);
    REQUIRE(subfolder_idx >= 0);
    REQUIRE(regular_file_idx >= 0);

    const auto src_file_item = src_panel.data.EntryAtSortPosition(src_panel.data.SortedIndexForName("file.txt"));
    REQUIRE(src_file_item);

    auto make_local_drag = [&](PanelController *_source_controller, NSDragOperation _mask) {
        auto *source = [[FilesDraggingSource alloc] initWithSourceController:_source_controller];
        [source addItem:[[PanelDraggingItem alloc] initWithItem:src_file_item]];
        auto *info = [DragReceiverTestDraggingInfo new];
        info.draggingSource = source;
        info.draggingSourceOperationMask = _mask;
        info.draggingPasteboard = AsPasteboard([[DragReceiverTestPasteboard alloc] initWithTypes:@[] urls:@[]]);
        return info;
    };

    auto make_receiver = [&](DragReceiverTestPanelStub *_target,
                             DragReceiverTestDraggingInfo *_info,
                             int _over_idx,
                             bool _shield,
                             bool _allow_folders) {
        return DragReceiver(
            AsPanel(_target), AsDragInfo(_info), _over_idx, *env.fs_man, *env.host, _shield, _allow_folders);
    };

    SECTION("Shield blocks both normal subfolders and dotdot while allowing current folder")
    {
        auto *drag = make_local_drag(AsPanel(src_panel), NSDragOperationEvery);

        // Without Shift (allowDraggingIntoFolders = true): subfolder and ".." both accept drops.
        CHECK(make_receiver(dst_panel, drag, subfolder_idx, false, true).Validate() == NSDragOperationMove);
        CHECK(make_receiver(dst_panel, drag, dotdot_idx, false, true).Validate() == NSDragOperationMove);
        CHECK(make_receiver(dst_panel, drag, regular_file_idx, false, true).Validate() == NSDragOperationNone);

        // With Shift (shield_subfolders = true): subfolder and ".." are both rejected,
        // while the whole-panel drop target (-1) accepts the drop into the current folder.
        CHECK(make_receiver(dst_panel, drag, subfolder_idx, true, true).Validate() == NSDragOperationNone);
        CHECK(make_receiver(dst_panel, drag, dotdot_idx, true, true).Validate() == NSDragOperationNone);
        CHECK(make_receiver(dst_panel, drag, -1, true, true).Validate() == NSDragOperationMove);
    }

    SECTION("Shield does not invert allowDraggingIntoFolders=false")
    {
        auto *drag = make_local_drag(AsPanel(src_panel), NSDragOperationEvery);

        CHECK(make_receiver(dst_panel, drag, subfolder_idx, false, false).Validate() == NSDragOperationNone);
        CHECK(make_receiver(dst_panel, drag, subfolder_idx, true, false).Validate() == NSDragOperationNone);
        CHECK(make_receiver(dst_panel, drag, -1, true, false).Validate() == NSDragOperationMove);
    }

    SECTION("Shield composes with Option (Copy), Command (Move), and Command+Option (Link)")
    {
        auto *copy_drag = make_local_drag(AsPanel(src_panel), NSDragOperationCopy);
        CHECK(make_receiver(dst_panel, copy_drag, -1, true, true).Validate() == NSDragOperationCopy);

        auto *move_drag = make_local_drag(AsPanel(src_panel), NSDragOperationGeneric);
        CHECK(make_receiver(dst_panel, move_drag, -1, true, true).Validate() == NSDragOperationMove);

        auto *link_drag = make_local_drag(AsPanel(src_panel), NSDragOperationLink);
        CHECK(make_receiver(dst_panel, link_drag, -1, true, true).Validate() == NSDragOperationLink);
    }

    SECTION("Same-panel drag with Shield returns None and Receive refuses to execute")
    {
        auto *same_panel_drag = make_local_drag(AsPanel(dst_panel), NSDragOperationEvery);

        // Without Shift, dragging onto a subfolder in the same panel is allowed.
        CHECK(make_receiver(dst_panel, same_panel_drag, subfolder_idx, false, true).Validate() == NSDragOperationMove);

        // With Shift, both subfolder and whole-panel (-1) reject same-panel drags.
        CHECK(make_receiver(dst_panel, same_panel_drag, subfolder_idx, true, true).Validate() == NSDragOperationNone);
        auto whole_panel_rx = make_receiver(dst_panel, same_panel_drag, -1, true, true);
        CHECK(whole_panel_rx.Validate() == NSDragOperationNone);
        CHECK_FALSE(whole_panel_rx.Receive());
    }

    SECTION("Non-uniform and read-only panels reject Shield drops")
    {
        auto *drag = make_local_drag(AsPanel(src_panel), NSDragOperationEvery);

        auto *const non_uniform_panel =
            [[DragReceiverTestPanelStub alloc] initWithDirectory:dst_dir_str
                                                            host:env.host
                                                         uniform:false
                                                         entries:{{"subfolder", true}, {"existing.txt", false}}];
        CHECK(make_receiver(non_uniform_panel, drag, -1, true, true).Validate() == NSDragOperationNone);

        auto *const readonly_panel = [[DragReceiverTestPanelStub alloc] initWithDirectory:"/"
                                                                                     host:VFSHost::DummyHost()
                                                                                  uniform:true
                                                                                  entries:{{"subfolder", true}}];
        CHECK(make_receiver(readonly_panel, drag, -1, true, true).Validate() == NSDragOperationNone);
    }

    SECTION("External Finder URL drag respects Shield mode")
    {
        NSURL *const file_url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:(src_dir / "file.txt").c_str()]];
        auto *pb = [[DragReceiverTestPasteboard alloc] initWithTypes:@[FilesDraggingSource.fileURLsDragUTI]
                                                                urls:@[file_url]];

        auto *info = [DragReceiverTestDraggingInfo new];
        info.draggingSource = nil;
        info.draggingSourceOperationMask = NSDragOperationEvery;
        info.draggingPasteboard = AsPasteboard(pb);

        // Without Shift: subfolder accepts Finder drop.
        CHECK(make_receiver(dst_panel, info, subfolder_idx, false, true).Validate() != NSDragOperationNone);

        // With Shift: subfolder and ".." reject, current folder (-1) accepts.
        CHECK(make_receiver(dst_panel, info, subfolder_idx, true, true).Validate() == NSDragOperationNone);
        CHECK(make_receiver(dst_panel, info, dotdot_idx, true, true).Validate() == NSDragOperationNone);
        CHECK(make_receiver(dst_panel, info, -1, true, true).Validate() != NSDragOperationNone);

        // External multi-URL drag keeps reporting its full item count and list formation.
        NSURL *const file_url2 =
            [NSURL fileURLWithPath:[NSString stringWithUTF8String:(dst_dir / "existing.txt").c_str()]];
        auto *multi_pb = [[DragReceiverTestPasteboard alloc] initWithTypes:@[FilesDraggingSource.fileURLsDragUTI]
                                                                      urls:@[file_url, file_url2]];
        auto *multi_info = [DragReceiverTestDraggingInfo new];
        multi_info.draggingSource = nil;
        multi_info.draggingSourceOperationMask = NSDragOperationEvery;
        multi_info.draggingPasteboard = AsPasteboard(multi_pb);
        CHECK(make_receiver(dst_panel, multi_info, -1, true, true).Validate() != NSDragOperationNone);
        CHECK(multi_info.numberOfValidItemsForDrop == 2);
        CHECK(multi_info.draggingFormation == NSDraggingFormationList);
    }
}

TEST_CASE("Large selection (20k) drag source, OpenWith dedup, and JoinItemStrings")
{
    const auto &env = NativeEnv();
    const TempTestDir tmp;
    const auto src_dir = tmp.directory / "src_20k";
    const auto dst_dir = tmp.directory / "dst_20k";
    std::filesystem::create_directories(src_dir);
    std::filesystem::create_directories(dst_dir);
    const std::string src_dir_str = src_dir.string() + "/";
    const std::string dst_dir_str = dst_dir.string() + "/";

    constexpr size_t kItemCount = 20000;
    std::vector<std::pair<std::string, bool>> entries;
    entries.reserve(kItemCount);
    entries.emplace_back("folder_0", true);
    static constexpr std::array<const char *, 4> kExts = {".txt", ".TXT", ".jpg", ""};
    for( size_t i = 1; i < kItemCount; ++i ) {
        entries.emplace_back("file_" + std::to_string(i) + kExts[i % kExts.size()], false);
    }

    auto *const src_panel = [[DragReceiverTestPanelStub alloc] initWithDirectory:src_dir_str
                                                                            host:env.host
                                                                         uniform:true
                                                                         entries:entries];
    auto *const dst_panel = [[DragReceiverTestPanelStub alloc] initWithDirectory:dst_dir_str
                                                                            host:env.host
                                                                         uniform:true
                                                                         entries:{{"existing_sub", true}}];

    std::vector<VFSListingItem> all_items;
    all_items.reserve(kItemCount);
    for( int i = 0; i < src_panel.data.SortedEntriesCount(); ++i )
        all_items.emplace_back(src_panel.data.EntryAtSortPosition(i));
    REQUIRE(all_items.size() == kItemCount);

    SECTION("FilesDraggingSource precomputes O(1) metadata and gates external drops above 2000 items")
    {
        NSDraggingSession *const dummy_session = AsDraggingSession([NSObject new]);
        auto *source = [[FilesDraggingSource alloc] initWithSourceController:AsPanel(src_panel)];
        [source setItems:all_items allowExternalDrop:(all_items.size() <= DragSender::Impl::kMaxExternalDragItems)];

        CHECK(source.items.size() == kItemCount);
        CHECK(source.hasCommonDirectory);
        CHECK(source.commonDirectory == src_dir_str);
        CHECK(source.areAllHostsNative);
        CHECK_FALSE(source.allowExternalDrop);
        CHECK([source draggingSession:dummy_session
                  sourceOperationMaskForDraggingContext:NSDraggingContextOutsideApplication] == NSDragOperationNone);
        CHECK([source draggingSession:dummy_session
                  sourceOperationMaskForDraggingContext:NSDraggingContextWithinApplication] != NSDragOperationNone);

        CHECK([source containsItemInDirectory:src_dir_str host:env.host]);
        CHECK_FALSE([source containsItemInDirectory:dst_dir_str host:env.host]);
        CHECK([source containsDraggedDirectoryWithTrailingSlash:(src_dir_str + "folder_0/") host:env.host]);
        CHECK_FALSE([source containsDraggedDirectoryWithTrailingSlash:(dst_dir_str + "existing_sub/") host:env.host]);

        auto *drag = [DragReceiverTestDraggingInfo new];
        drag.draggingSource = source;
        drag.draggingSourceOperationMask = NSDragOperationEvery;
        drag.draggingPasteboard = AsPasteboard([[DragReceiverTestPasteboard alloc] initWithTypes:@[] urls:@[]]);

        CHECK(DragReceiver(AsPanel(dst_panel), AsDragInfo(drag), -1, *env.fs_man, *env.host, true, true).Validate() ==
              NSDragOperationMove);
        CHECK(drag.numberOfValidItemsForDrop == 1);
        CHECK(drag.draggingFormation == NSDraggingFormationNone);

        // Verify <= 2000 items keeps external drop enabled.
        std::vector<VFSListingItem> small_batch(all_items.begin(), all_items.begin() + 200);
        auto *small_source = [[FilesDraggingSource alloc] initWithSourceController:AsPanel(src_panel)];
        [small_source setItems:std::move(small_batch)
             allowExternalDrop:(200 <= DragSender::Impl::kMaxExternalDragItems)];
        CHECK(small_source.allowExternalDrop);
        CHECK([small_source draggingSession:dummy_session
                  sourceOperationMaskForDraggingContext:NSDraggingContextOutsideApplication] != NSDragOperationNone);
    }

    SECTION("LauchServicesHandlers deduplicates representative items above threshold")
    {
        // <= 32 items: exact 1-to-1 indices.
        const auto small_span = std::span<const VFSListingItem>{all_items.data(), 20};
        CHECK(nc::core::LauchServicesHandlers::SelectRepresentativeItemIndices(small_span).size() == 20);

        // 20,000 items with 1 dir + .txt/.TXT (merged case-insensitively) + .jpg + no-ext => 4 reps.
        const auto reps = nc::core::LauchServicesHandlers::SelectRepresentativeItemIndices(all_items);
        CHECK(reps.size() == 4);
    }

    SECTION("JoinItemStrings joins 20,000 items linearly with exact output")
    {
        const std::string joined =
            nc::panel::actions::JoinItemStrings(all_items, "\n", [](const VFSListingItem &_i) { return _i.Path(); });
        CHECK(std::ranges::count(joined, '\n') == static_cast<ptrdiff_t>(kItemCount - 1));
        CHECK(joined.starts_with(all_items.front().Path()));
        CHECK(joined.ends_with(all_items.back().Path()));
    }
}

TEST_CASE("PanelDraggingFileURLWriter publishes 1-to-1 file URLs and private drag UTI on pasteboard")
{
    CHECK([[PanelDraggingFileURLWriter alloc] initWithURL:nil includePrivateUTI:true] == nil);

    NSPasteboard *const pb = [NSPasteboard pasteboardWithUniqueName];
    REQUIRE(pb != nil);
    [pb clearContents];

    NSURL *const u1 = [NSURL fileURLWithFileSystemRepresentation:"/tmp/clip one.mp4"
                                                     isDirectory:false
                                                   relativeToURL:nil];
    NSURL *const u2 = [NSURL fileURLWithFileSystemRepresentation:"/tmp/视频测试.mkv"
                                                     isDirectory:false
                                                   relativeToURL:nil];
    REQUIRE(u1 != nil);
    REQUIRE(u2 != nil);

    PanelDraggingFileURLWriter *const writer0 = [[PanelDraggingFileURLWriter alloc] initWithURL:u1
                                                                              includePrivateUTI:true];
    REQUIRE(writer0 != nil);
    REQUIRE([pb writeObjects:@[writer0, u2]]);

    NSArray<NSPasteboardItem *> *const items = pb.pasteboardItems;
    REQUIRE(items.count == 2);
    CHECK([items[0].types containsObject:FilesDraggingSource.fileURLsDragUTI]);
    CHECK([items[0].types containsObject:FilesDraggingSource.privateDragUTI]);
    CHECK([items[1].types containsObject:FilesDraggingSource.fileURLsDragUTI]);
    CHECK([pb availableTypeFromArray:@[NSPasteboardTypeURL]] != nil);

    NSArray<NSURL *> *const read_urls = [pb readObjectsForClasses:@[NSURL.class]
                                                          options:@{
                                                              NSPasteboardURLReadingFileURLsOnlyKey: @YES
                                                          }];
    REQUIRE(read_urls.count == 2);
    CHECK([read_urls[0].path isEqualToString:u1.path]);
    CHECK([read_urls[1].path isEqualToString:u2.path]);

    [pb releaseGlobally];
}

namespace {

class WritableNonNativeHost final : public VFSHost
{
public:
    WritableNonNativeHost() : VFSHost("/virtual", nullptr, "ut_writable_virtual") {}
    bool IsWritable() const override { return true; }
    bool IsNativeFS() const noexcept override { return false; }
    VFSConfiguration Configuration() const override { return VFSConfiguration{VFSHost::DummyHost()->Configuration()}; }
};

} // namespace

TEST_CASE("LauchServicesHandlers::SelectRepresentativePathIndices keeps extensionless dir and file separately")
{
    const TempTestDir tmp;
    std::vector<std::string> paths;
    paths.reserve(34);
    for( int i = 0; i < 33; ++i ) {
        const auto dir = tmp.directory / ("dir_" + std::to_string(i));
        std::filesystem::create_directories(dir);
        paths.push_back(dir.string());
    }
    const auto makefile = tmp.directory / "Makefile";
    {
        std::ofstream ofs(makefile);
        ofs << "all:\n";
    }
    paths.push_back(makefile.string());

    const auto reps = nc::core::LauchServicesHandlers::SelectRepresentativePathIndices(paths);
    REQUIRE(reps.size() == 2);
    CHECK(reps[0] == 0);
    CHECK(reps[1] == 33);
}

TEST_CASE("DragReceiver::BuildOperationForURLs handles modifier masks and writable VFS")
{
    const auto &env = NativeEnv();
    const TempTestDir tmp;
    const auto src_dir = tmp.directory / "src";
    const auto dst_dir = tmp.directory / "dst";
    std::filesystem::create_directories(src_dir);
    std::filesystem::create_directories(dst_dir);
    const auto src_file = src_dir / "item.bin";
    {
        std::ofstream ofs(src_file);
        ofs << "x";
    }
    NSURL *const src_url = [NSURL fileURLWithFileSystemRepresentation:src_file.c_str()
                                                          isDirectory:false
                                                        relativeToURL:nil];
    REQUIRE(src_url != nil);

    auto *const native_dst = [[DragReceiverTestPanelStub alloc] initWithDirectory:(dst_dir.string() + "/")
                                                                             host:env.host
                                                                          uniform:true
                                                                          entries:{}];
    auto virtual_host = std::make_shared<WritableNonNativeHost>();
    auto *const virtual_dst = [[DragReceiverTestPanelStub alloc] initWithDirectory:"/"
                                                                              host:virtual_host
                                                                           uniform:true
                                                                           entries:{}];

    auto validate = [&](DragReceiverTestPanelStub *_dst, NSDragOperation _mask) {
        auto *drag = [DragReceiverTestDraggingInfo new];
        drag.draggingSource = nil;
        drag.draggingSourceOperationMask = _mask;
        drag.draggingPasteboard =
            AsPasteboard([[DragReceiverTestPasteboard alloc] initWithTypes:@[FilesDraggingSource.fileURLsDragUTI]
                                                                      urls:@[src_url]]);
        return DragReceiver(AsPanel(_dst), AsDragInfo(drag), -1, *env.fs_man, *env.host, true, true).Validate();
    };

    // Cmd drag (exact Generic) moves even on writable non-native VFS.
    CHECK(validate(virtual_dst, NSDragOperationGeneric) == NSDragOperationMove);
    // Option+Cmd (Link or Copy|Generic) creates symlinks on native host.
    CHECK(validate(native_dst, NSDragOperationLink) == NSDragOperationLink);
    CHECK(validate(native_dst, NSDragOperationCopy | NSDragOperationGeneric) == NSDragOperationLink);
    // Parallels Desktop advertises Copy|Link and should copy.
    CHECK(validate(native_dst, NSDragOperationCopy | NSDragOperationLink) == NSDragOperationCopy);
    // Exact Copy stays Copy.
    CHECK(validate(native_dst, NSDragOperationCopy) == NSDragOperationCopy);
}

TEST_CASE("PanelDraggingFilePromiseProvider derives concrete UTType from extension")
{
    const auto listing = ProduceListing(
        "/tmp/", VFSHost::DummyHost(), {{"photo.png", false}, {"folder", true}, {"unknown.nc_ext_xyz", false}});
    auto *const png = [[PanelDraggingFilePromiseProvider alloc] initWithItem:listing->Item(0)
                                                                  nativeHost:NativeEnv().host];
    auto *const dir = [[PanelDraggingFilePromiseProvider alloc] initWithItem:listing->Item(1)
                                                                  nativeHost:NativeEnv().host];
    auto *const unk = [[PanelDraggingFilePromiseProvider alloc] initWithItem:listing->Item(2)
                                                                  nativeHost:NativeEnv().host];
    REQUIRE(png != nil);
    REQUIRE(dir != nil);
    REQUIRE(unk != nil);
    CHECK([png.fileType isEqualToString:UTTypePNG.identifier]);
    CHECK([dir.fileType isEqualToString:UTTypeFolder.identifier]);
    CHECK([unk.fileType isEqualToString:UTTypeData.identifier]);
}

TEST_CASE("DragReceiver ignores non-file URLs without crashing")
{
    const auto &env = NativeEnv();
    const TempTestDir tmp;
    const auto src_dir = tmp.directory / "src";
    const auto dst_dir = tmp.directory / "dst";
    std::filesystem::create_directories(src_dir);
    std::filesystem::create_directories(dst_dir);
    const auto src_file = src_dir / "file.txt";
    {
        std::ofstream ofs(src_file);
        ofs << "data";
    }
    NSURL *const file_url = [NSURL fileURLWithFileSystemRepresentation:src_file.c_str()
                                                           isDirectory:false
                                                         relativeToURL:nil];
    NSURL *const dst_dir_url = [NSURL fileURLWithFileSystemRepresentation:dst_dir.c_str()
                                                              isDirectory:true
                                                            relativeToURL:nil];
    NSURL *const web_url = [NSURL URLWithString:@"https://example.com/file.txt"];
    REQUIRE(file_url != nil);
    REQUIRE(dst_dir_url != nil);
    REQUIRE(web_url != nil);
    REQUIRE_FALSE(web_url.isFileURL);

    auto *const dst_panel = [[DragReceiverTestPanelStub alloc] initWithDirectory:(dst_dir.string() + "/")
                                                                            host:env.host
                                                                         uniform:true
                                                                         entries:{}];

    auto make_drag = [&](NSArray<NSURL *> *_urls, NSDragOperation _mask) {
        auto *const drag = [DragReceiverTestDraggingInfo new];
        drag.draggingSource = nil;
        drag.draggingSourceOperationMask = _mask;
        drag.draggingPasteboard =
            AsPasteboard([[DragReceiverTestPasteboard alloc] initWithTypes:@[FilesDraggingSource.fileURLsDragUTI]
                                                                      urls:_urls]);
        return drag;
    };

    SECTION("Non-file URLs alone are rejected cleanly without throwing")
    {
        auto *const drag = make_drag(@[web_url], NSDragOperationEvery);
        DragReceiver rx(AsPanel(dst_panel), AsDragInfo(drag), -1, *env.fs_man, *env.host, true, true);
        CHECK(rx.Validate() == NSDragOperationNone);
        CHECK(drag.numberOfValidItemsForDrop == 0);
        CHECK_FALSE(rx.Receive());
    }

    SECTION("Leading non-file URL in mixed pasteboard is skipped while file URL is accepted")
    {
        auto *const drag = make_drag(@[web_url, file_url], NSDragOperationCopy);
        DragReceiver rx(AsPanel(dst_panel), AsDragInfo(drag), -1, *env.fs_man, *env.host, true, true);
        CHECK(rx.Validate() == NSDragOperationCopy);
        CHECK(drag.numberOfValidItemsForDrop == 1);
    }

    SECTION("Self-drop onto destination folder is still rejected when preceded by a non-file URL")
    {
        auto *const drag = make_drag(@[web_url, dst_dir_url], NSDragOperationEvery);
        DragReceiver rx(AsPanel(dst_panel), AsDragInfo(drag), -1, *env.fs_man, *env.host, true, true);
        CHECK(rx.Validate() == NSDragOperationNone);
    }
}

//@end
