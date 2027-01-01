// Copyright (C) 2026 NC Fork contributors. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <Config/ConfigImpl.h>
#include <Config/Json.h>
#include <Config/NonPersistentOverwritesStorage.h>
#include <CUI/DestructiveButton.h>
#include <NimbleCommander/Core/ActionsShortcutsManager.h>
#include <NimbleCommander/Core/Theming/ThemesManager.h>
#include <NimbleCommander/States/FilePanels/DragReceiver.h>
#include <NimbleCommander/States/FilePanels/FilesDraggingSource.h>
#include <NimbleCommander/States/FilePanels/Helpers/FileCollectorStorage.h>
#include <NimbleCommander/States/FilePanels/Helpers/FileCollectorWatcher.h>
#include <NimbleCommander/States/FilePanels/PanelAux.h>
#include <NimbleCommander/States/FilePanels/PanelController.h>
#include <NimbleCommander/States/FilePanels/PanelOverlay.h>
#include <NimbleCommander/States/FilePanels/Views/FileCollectorOverlay.h>
#include <NimbleCommander/States/FilePanels/Views/FilePanelMainSplitView.h>
#include <NimbleCommander/States/FilePanels/Views/QuickLookOverlay.h>
#include <NimbleCommander/States/FilePanels/Views/QuickLookPanel.h>
#include <NimbleCommander/States/FilePanels/Views/QuickLookVFSBridge.h>
#include <Utility/FSEventsDirUpdateImpl.h>
#include <Utility/FSEventsFileUpdateImpl.h>
#include <Utility/NativeFSManagerImpl.h>
#include <Utility/TemporaryFileStorageImpl.h>
#include <Panel/PanelData.h>
#include <VFS/Native.h>
#include <VFS/VFSListingInput.h>
#include <Cocoa/Cocoa.h>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstddef>
#include <fcntl.h>
#include <fstream>
#include <mutex>
#include <numeric>
#include <objc/message.h>
#include <sstream>
#include <sys/dirent.h>
#include <sys/stat.h>
#include <unistd.h>

#define PREFIX "FileCollector "

using namespace nc::panel;

namespace {

template <typename T>
T &CppIvarRef(id _obj, const char *_ivar_name)
{
    const Ivar ivar = class_getInstanceVariable(object_getClass(_obj), _ivar_name);
    REQUIRE(ivar != nullptr);
    void *const raw = (__bridge void *)_obj;
    return *reinterpret_cast<T *>(static_cast<std::byte *>(raw) + ivar_getOffset(ivar));
}

std::filesystem::path TouchFile(const std::filesystem::path &_path, const std::string &_content = "hello")
{
    std::filesystem::create_directories(_path.parent_path());
    std::ofstream ofs(_path, std::ios::binary);
    ofs << _content;
    return _path;
}

std::vector<CollectedItemInput> MakeProbedInputs(const std::vector<std::string> &_paths)
{
    std::vector<CollectedItemInput> inputs;
    inputs.reserve(_paths.size());
    for( const auto &raw : _paths ) {
        const auto probe = FileCollectorStorage::ProbePathStatus(raw);
        inputs.push_back(CollectedItemInput{
            .path = probe.path.empty() ? raw : probe.path,
            .is_dir = probe.is_dir,
            .size = probe.size,
            .status = probe.path.empty() ? CollectedItemStatus::Unknown : probe.status,
        });
    }
    return inputs;
}

constexpr auto g_ConfigJSON = R"({
    "hotkeyOverrides_v1": {},
    "current": "test",
    "themes": {
        "themes_v1": [
            {"themeName": "test"}
        ]
    },
    "filePanel": {
        "general": {
            "archivesExtensionsWhitelist": "zip, tar, tgz, tbz, tbz2, txz, tzst, gz, 7z, rar, zst"
        },
        "quickSearch": {
            "typingView": true,
            "softFiltering": false,
            "whereToFind": 0,
            "keyOption": 3,
            "ignoreCharacters": " "
        }
    }
})";

struct CollectorSplitViewFixture {
    nc::config::ConfigImpl config{g_ConfigJSON, std::make_shared<nc::config::NonPersistentOverwritesStorage>("")};
    nc::core::ActionsShortcutsManager shortcuts{{}, {}, config};
    nc::ThemesManager themes{config, "current", "themes", true};
    std::vector<__weak FilePanelMainSplitView *> created;

    ~CollectorSplitViewFixture()
    {
        @autoreleasepool {
            for( const auto &weak_split : created ) {
                if( FilePanelMainSplitView *const split = weak_split ) {
                    [NSObject cancelPreviousPerformRequestsWithTarget:split];
                    for( NSView *const sub in split.subviews )
                        [NSObject cancelPreviousPerformRequestsWithTarget:sub];
                }
            }
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, false);
        }
        for( const auto &weak_split : created )
            CHECK(weak_split == nil);
    }

    FilePanelMainSplitView *Make(NSRect _frame)
    {
        FilePanelMainSplitView *const split = [[FilePanelMainSplitView alloc] initWithFrame:_frame
                                                                    actionsShortcutsManager:shortcuts
                                                                              themesManager:themes];
        created.emplace_back(split);
        return split;
    }
};

struct CollectorNativeEnv {
    std::shared_ptr<nc::utility::FSEventsFileUpdate> fsevents;
    std::shared_ptr<nc::utility::NativeFSManager> fs_man;
    std::shared_ptr<nc::vfs::NativeHost> host;
};

const CollectorNativeEnv &NativeEnv()
{
    [[clang::no_destroy]] static const auto env = [] {
        auto e = std::make_unique<CollectorNativeEnv>();
        e->fsevents = std::make_shared<nc::utility::FSEventsFileUpdateImpl>();
        e->fs_man = std::make_shared<nc::utility::NativeFSManagerImpl>();
        e->host = std::make_shared<nc::vfs::NativeHost>(*e->fs_man, *e->fsevents);
        return e;
    }();
    return *env;
}

} // namespace

TEST_CASE(PREFIX "FileCollectorStorage path normalization and splitting")
{
    CHECK(FileCollectorStorage::NormalizePath("").empty());
    CHECK(FileCollectorStorage::NormalizePath("relative/path").empty());
    CHECK(FileCollectorStorage::NormalizePath("/") == "/");
    CHECK(FileCollectorStorage::NormalizePath("///") == "/");
    CHECK(FileCollectorStorage::NormalizePath("/a//b///c/") == "/a/b/c");

    const auto [d1, f1] = FileCollectorStorage::SplitDirectoryAndFilename("/Users/test/report.pdf");
    CHECK(d1 == "/Users/test/");
    CHECK(f1 == "report.pdf");

    const auto [d2, f2] = FileCollectorStorage::SplitDirectoryAndFilename("/top");
    CHECK(d2 == "/");
    CHECK(f2 == "top");
}

TEST_CASE(PREFIX "FileCollectorStorage multi-tab lifecycle, deduplication, and undo/redo")
{
    const TempTestDir tmp;
    const auto f1 = TouchFile(tmp.directory / "alpha.txt", "12345");
    const auto f2 = TouchFile(tmp.directory / "beta.txt", "12");
    const auto dir1 = tmp.directory / "sub";
    std::filesystem::create_directories(dir1);

    FileCollectorStorage storage(tmp.directory / "collector.json", "Default", false);
    REQUIRE(storage.CollectionSummaries().size() == 1);
    const std::string default_id = storage.ActiveCollectionId();
    CHECK(storage.CollectionSummaries().front().title == "Default");

    // Add paths with duplicates and invalid entries
    const std::vector<std::string> batch{f1.string(), f1.string() + "/", dir1.string(), "relative.txt", f2.string()};
    const auto res = storage.AddItems(default_id, MakeProbedInputs(batch));
    CHECK(res.added_count == 3);
    CHECK(res.duplicate_count == 1);
    CHECK(res.rejected_count == 1);
    CHECK(storage.TotalItemsCount() == 3);

    // Re-adding existing item reports duplicate index
    const std::vector<std::string> dup_batch{f2.string()};
    const auto dup_res = storage.AddItems(default_id, MakeProbedInputs(dup_batch));
    CHECK(dup_res.added_count == 0);
    CHECK(dup_res.duplicate_count == 1);
    REQUIRE(dup_res.duplicate_indices.size() == 1);
    CHECK(dup_res.duplicate_indices.front() == 2);

    // Reorder item 2 -> index 0
    const std::vector<size_t> move_src{2};
    CHECK(storage.ReorderItems(default_id, move_src, 0));
    auto col = storage.CollectionSnapshotById(default_id);
    REQUIRE(col != nullptr);
    CHECK(col->items[0].filename == "beta.txt");
    CHECK(col->items[1].filename == "alpha.txt");

    // Undo reorder
    CHECK(storage.CanUndo());
    CHECK(storage.Undo());
    col = storage.CollectionSnapshotById(default_id);
    REQUIRE(col != nullptr);
    CHECK(col->items[0].filename == "alpha.txt");
    CHECK(storage.CanRedo());
    CHECK(storage.Redo());
    col = storage.CollectionSnapshotById(default_id);
    REQUIRE(col != nullptr);
    CHECK(col->items[0].filename == "beta.txt");

    // Create, rename, and delete collection
    const std::string proj_id = storage.CreateCollection("Project A");
    CHECK(storage.ActiveCollectionId() == proj_id);
    CHECK(storage.CollectionSummaries().size() == 2);
    CHECK(storage.RenameCollection(proj_id, "Renamed A"));
    CHECK(storage.CollectionSnapshotById(proj_id)->title == "Renamed A");
    CHECK(storage.DeleteCollection(proj_id));
    CHECK(storage.CollectionSummaries().size() == 1);
    CHECK(storage.ActiveCollectionId() == default_id);

    // Clear + undo restores items
    CHECK(storage.ClearCollection(default_id) == 3);
    CHECK(storage.TotalItemsCount() == 0);
    CHECK(storage.Undo());
    CHECK(storage.TotalItemsCount() == 3);

    // Deleting the last remaining tab resets to a fresh empty default tab (never 0 tabs)
    CHECK(storage.DeleteCollection(default_id));
    CHECK(storage.CollectionSummaries().size() == 1);
    REQUIRE(storage.ActiveCollectionSnapshot() != nullptr);
    CHECK(storage.ActiveCollectionSnapshot()->items.empty());
    CHECK(storage.Undo());
    CHECK(storage.TotalItemsCount() == 3);
}

TEST_CASE(PREFIX "FileCollectorStorage ProbePathStatus handles valid, symlink, missing, and unmounted paths")
{
    const TempTestDir tmp;
    const auto real_file = TouchFile(tmp.directory / "doc.txt", "abcdef");
    const auto good_link = tmp.directory / "link_ok";
    const auto broken_link = tmp.directory / "link_broken";
    std::filesystem::create_symlink(real_file, good_link);
    std::filesystem::create_symlink(tmp.directory / "nonexistent_target", broken_link);

    const auto p_file = FileCollectorStorage::ProbePathStatus(real_file.string());
    CHECK(p_file.status == CollectedItemStatus::Valid);
    CHECK_FALSE(p_file.is_dir);
    CHECK(p_file.size == 6);

    const auto p_dir = FileCollectorStorage::ProbePathStatus(tmp.directory.string());
    CHECK(p_dir.status == CollectedItemStatus::Valid);
    CHECK(p_dir.is_dir);

    // lstat treats symlink itself as valid (never blocks/follows dead target)
    const auto p_good_link = FileCollectorStorage::ProbePathStatus(good_link.string());
    CHECK(p_good_link.status == CollectedItemStatus::Valid);
    const auto p_broken_link = FileCollectorStorage::ProbePathStatus(broken_link.string());
    CHECK(p_broken_link.status == CollectedItemStatus::Valid);

    const auto p_missing = FileCollectorStorage::ProbePathStatus((tmp.directory / "gone.txt").string());
    CHECK(p_missing.status == CollectedItemStatus::Missing);

    const auto p_unmounted =
        FileCollectorStorage::ProbePathStatus("/Volumes/NCForkNonExistentVolume_XYZ987/folder/file.dat");
    CHECK(p_unmounted.status == CollectedItemStatus::Unmounted);
}

TEST_CASE(PREFIX "FileCollectorStorage JSON persistence roundtrip and observer invocation outside lock")
{
    const TempTestDir tmp;
    const auto json_path = tmp.directory / "sub" / "file_collector.json";
    const auto f1 = TouchFile(tmp.directory / "one.txt", "1");
    const auto f2 = TouchFile(tmp.directory / "two.txt", "22");

    std::string second_id;
    {
        FileCollectorStorage s1(json_path, "Default", false);
        bool observer_reentered = false;
        const auto ticket = s1.ObserveChanges(FileCollectorStorage::CollectionsChanged, [&] {
            // Re-entering storage query inside observer proves m_Lock is NOT held during FireObservers.
            observer_reentered = (s1.TotalItemsCount() >= 1);
        });
        const std::vector<std::string> p1{f1.string()};
        s1.AddItems(s1.ActiveCollectionId(), MakeProbedInputs(p1));
        CHECK(observer_reentered);

        second_id = s1.CreateCollection("Work");
        const std::vector<std::string> p2{f2.string()};
        s1.AddItems(second_id, MakeProbedInputs(p2));
        s1.FlushPersistence();
        (void)ticket;
    }

    // Remove f1 externally and reload from disk
    std::filesystem::remove(f1);
    FileCollectorStorage s2(json_path, "Default", false);
    const auto summaries = s2.CollectionSummaries();
    REQUIRE(summaries.size() == 2);
    CHECK(s2.ActiveCollectionId() == second_id);
    CHECK(s2.TotalItemsCount() == 2);

    const auto &default_col = summaries.front();
    const auto probe = FileCollectorStorage::ProbePathStatus(f1.string());
    CHECK(probe.status == CollectedItemStatus::Missing);
    const std::vector<PathProbeResult> updates{probe};
    CHECK(s2.ApplyStatusUpdates(default_col.id, updates));
    CHECK(s2.TotalMissingCount() == 1);
    CHECK(s2.RemoveMissingItems(default_col.id) == 1);
    CHECK(s2.TotalItemsCount() == 1);
}

TEST_CASE(PREFIX "FileCollectorStorage RemovePaths removes only specified moved items")
{
    const TempTestDir tmp;
    const auto f1 = TouchFile(tmp.directory / "a.txt", "a");
    const auto f2 = TouchFile(tmp.directory / "b.txt", "b");
    const auto f3 = TouchFile(tmp.directory / "c.txt", "c");

    FileCollectorStorage storage(tmp.directory / "c.json", "Default", false);
    const std::string cid = storage.ActiveCollectionId();
    const std::vector<std::string> all{f1.string(), f2.string(), f3.string()};
    storage.AddItems(cid, MakeProbedInputs(all));

    // Simulate only f2 actually moved
    const std::vector<std::string> moved{f2.string()};
    CHECK(storage.RemovePaths(cid, moved) == 1);
    const auto col = storage.CollectionSnapshotById(cid);
    REQUIRE(col != nullptr);
    REQUIRE(col->items.size() == 2);
    CHECK(col->items[0].filename == "a.txt");
    CHECK(col->items[1].filename == "c.txt");
}

@interface NCTestOverlay : NSView <NCPanelOverlay>
@property(nonatomic, copy) NSString *ident;
@property(nonatomic) NCPanelOverlayTabSwitchPolicy tabPolicy;
@property(nonatomic) bool suspendsForTransient;
@property(nonatomic) bool protectsFromTransient;
@property(nonatomic) int attachCount;
@property(nonatomic) int detachCount;
@property(nonatomic) int teardownCount;
@property(nonatomic, weak) PanelController *lastOwner;
@end

@implementation NCTestOverlay
@synthesize ident;
@synthesize tabPolicy;
@synthesize suspendsForTransient;
@synthesize protectsFromTransient;
@synthesize attachCount;
@synthesize detachCount;
@synthesize teardownCount;
@synthesize lastOwner;
- (NSString *)overlayIdentifier
{
    return self.ident;
}
- (NSView *)overlayView
{
    return self;
}
- (bool)overlayAcceptsFocus
{
    return true;
}
- (NCPanelOverlayTabSwitchPolicy)overlayTabSwitchPolicy
{
    return self.tabPolicy;
}
- (bool)overlaySuspendsForTransientOverlays
{
    return self.suspendsForTransient;
}
- (bool)overlayProtectsSlotFromTransientOverlays
{
    return self.protectsFromTransient;
}
- (void)overlayDidAttachToOwner:(PanelController *)_owner onSide:(NCPanelOverlaySide) [[maybe_unused]] _side
{
    ++self.attachCount;
    self.lastOwner = _owner;
}
- (void)overlayDidChangeOwner:(PanelController *)_new_owner
{
    self.lastOwner = _new_owner;
}
- (void)overlayDidDetach
{
    ++self.detachCount;
}
- (void)teardownOverlay
{
    ++self.teardownCount;
}
@end

TEST_CASE(PREFIX "NCPanelOverlayHost suspends collector for transient QuickLook and restores cleanly")
{
    CollectorSplitViewFixture fixture;
    @autoreleasepool {
        FilePanelMainSplitView *const split = fixture.Make(NSMakeRect(0, 0, 800, 600));
        NCPanelOverlayHost *const host = [[NCPanelOverlayHost alloc] initWithSplitView:split];

        PanelController *const owner1 = reinterpret_cast<PanelController *>([NSObject new]);
        PanelController *const owner2 = reinterpret_cast<PanelController *>([NSObject new]);

        NCTestOverlay *const collector = [[NCTestOverlay alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];
        collector.ident = NCPanelOverlayIdentifierFileCollector;
        collector.tabPolicy = NCPanelOverlayTabSwitchFollowOwner;
        collector.suspendsForTransient = true;

        NCTestOverlay *const quicklook = [[NCTestOverlay alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];
        quicklook.ident = NCPanelOverlayIdentifierQuickLook;
        quicklook.tabPolicy = NCPanelOverlayTabSwitchDismiss;

        NCTestOverlay *const terminal = [[NCTestOverlay alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];
        terminal.ident = NCPanelOverlayIdentifierTerminal;
        terminal.tabPolicy = NCPanelOverlayTabSwitchFollowOwner;
        terminal.protectsFromTransient = true;

        REQUIRE([host showOverlay:collector onSide:NCPanelOverlaySideRight owner:owner1 transient:false]);
        CHECK(host.activeOverlay == collector);
        CHECK(host.allowsTransientOverlay);
        CHECK(collector.attachCount == 1);

        // dismissTransientOverlayForOwner must leave a persistent Collector open.
        [host dismissTransientOverlayForOwner:owner1];
        CHECK(host.activeOverlay == collector);

        // Space QuickLook suspends Collector temporarily
        REQUIRE([host showOverlay:quicklook onSide:NCPanelOverlaySideRight owner:owner1 transient:true]);
        CHECK(host.activeOverlay == quicklook);
        CHECK([host suspendedOverlayWithIdentifier:NCPanelOverlayIdentifierFileCollector] == collector);
        CHECK([host isOverlayActiveOrSuspendedWithIdentifier:NCPanelOverlayIdentifierFileCollector]);
        CHECK(collector.detachCount == 1);

        // dismissTransientOverlayForOwner dismisses transient QuickLook and restores Collector.
        [host dismissTransientOverlayForOwner:owner1];
        CHECK(host.activeOverlay == collector);
        CHECK([host suspendedOverlayWithIdentifier:NCPanelOverlayIdentifierFileCollector] == nil);
        CHECK(collector.attachCount == 2);

        // Dismissing QuickLook via dismissActiveOverlay also restores Collector automatically
        REQUIRE([host showOverlay:quicklook onSide:NCPanelOverlaySideRight owner:owner1 transient:true]);
        [host dismissActiveOverlay];
        CHECK(host.activeOverlay == collector);
        CHECK([host suspendedOverlayWithIdentifier:NCPanelOverlayIdentifierFileCollector] == nil);
        CHECK(collector.attachCount == 3);

        // Owner tab switch during QuickLook restores Collector rebound to new owner
        REQUIRE([host showOverlay:quicklook onSide:NCPanelOverlaySideRight owner:owner1 transient:true]);
        [host handleTabSwitchToPanel:owner2 onSide:NCPanelOverlaySideLeft];
        CHECK(host.activeOverlay == collector);
        CHECK(collector.lastOwner == owner2);

        // Non-transient Terminal supersedes suspended Collector
        REQUIRE([host showOverlay:quicklook onSide:NCPanelOverlaySideRight owner:owner2 transient:true]);
        REQUIRE([host showOverlay:terminal onSide:NCPanelOverlaySideRight owner:owner2 transient:false]);
        CHECK([host suspendedOverlayWithIdentifier:NCPanelOverlayIdentifierFileCollector] == nil);

        // Teardown drains without restoring
        [host setCachedOverlay:collector forIdentifier:NCPanelOverlayIdentifierFileCollector];
        [host teardownAllOverlays];
        CHECK(host.activeOverlay == nil);
        CHECK(collector.teardownCount == 1);
        CHECK(terminal.teardownCount == 1);
    }
}

TEST_CASE(PREFIX "FileCollectorStorage async persistence flushes safely on destruction")
{
    const TempTestDir tmp;
    const auto json_path = tmp.directory / "async_collector.json";
    const auto f1 = TouchFile(tmp.directory / "f1.txt", "1");
    const auto f2 = TouchFile(tmp.directory / "f2.txt", "22");
    const auto f3 = TouchFile(tmp.directory / "f3.txt", "333");

    std::string work_id;
    {
        FileCollectorStorage s(json_path, "Default", true);
        const std::string def_id = s.ActiveCollectionId();
        const std::vector<std::string> batch1{f1.string(), f2.string()};
        s.AddItems(def_id, MakeProbedInputs(batch1));
        work_id = s.CreateCollection("Work");
        const std::vector<std::string> batch2{f3.string()};
        s.AddItems(work_id, MakeProbedInputs(batch2));
        // Immediate destruction triggers FlushPersistence() via condition_variable (no UAF/sleep).
    }

    FileCollectorStorage reloaded(json_path, "Default", false);
    REQUIRE(reloaded.CollectionSummaries().size() == 2);
    CHECK(reloaded.ActiveCollectionId() == work_id);
    CHECK(reloaded.TotalItemsCount() == 3);
}

@interface CollectorTestPanelStub : NSObject
- (instancetype)initWithDirectory:(std::string)_dir host:(VFSHostPtr)_host;
@property(nonatomic, readonly) const nc::panel::data::Model &data;
@property(nonatomic, readonly) bool isUniform;
@property(nonatomic, readonly) const VFSHostPtr &vfs;
@property(nonatomic, readonly) std::string currentDirectoryPath;
@end

@implementation CollectorTestPanelStub {
    nc::panel::data::Model m_Data;
    VFSHostPtr m_Host;
    std::string m_Directory;
}

- (instancetype)initWithDirectory:(std::string)_dir host:(VFSHostPtr)_host
{
    self = [super init];
    if( self ) {
        m_Directory = std::move(_dir);
        m_Host = std::move(_host);
    }
    return self;
}

- (const nc::panel::data::Model &)data
{
    return m_Data;
}

- (bool)isUniform
{
    return true;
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

@interface CollectorTestDraggingInfo : NSObject
@property(nonatomic) NSDragOperation draggingSourceOperationMask;
@property(nonatomic, strong) id draggingSource;
@property(nonatomic, strong) NSPasteboard *draggingPasteboard;
@property(nonatomic) NSInteger numberOfValidItemsForDrop;
@property(nonatomic) NSDraggingFormation draggingFormation;
@end

@implementation CollectorTestDraggingInfo
@synthesize draggingSourceOperationMask;
@synthesize draggingSource;
@synthesize draggingPasteboard;
@synthesize numberOfValidItemsForDrop;
@synthesize draggingFormation;
@end

TEST_CASE(PREFIX "FilesDraggingSource prefersCopyByDefault omits external delete and defaults to Copy")
{
    const auto &env = NativeEnv();
    const TempTestDir tmp;
    const auto src_dir = tmp.directory / "src";
    const auto dst_dir = tmp.directory / "dst";
    std::filesystem::create_directories(src_dir);
    std::filesystem::create_directories(dst_dir);
    const auto f1 = TouchFile(src_dir / "sample.txt", "data");
    const auto listing = env.host->FetchSingleItemListing(f1.c_str(), 0);
    REQUIRE(listing.has_value());

    FilesDraggingSource *const src = [[FilesDraggingSource alloc] initWithSourceController:nil];
    src.prefersCopyByDefault = true;
    [src setItems:{(*listing)->Item(0)} allowExternalDrop:true];

    NSDraggingSession *const dummy_session = reinterpret_cast<NSDraggingSession *>([NSObject new]);
    const NSDragOperation ext_mask = [src draggingSession:dummy_session
                    sourceOperationMaskForDraggingContext:NSDraggingContextOutsideApplication];
    CHECK((ext_mask & NSDragOperationCopy) != 0);
    CHECK((ext_mask & NSDragOperationGeneric) != 0);
    CHECK((ext_mask & NSDragOperationMove) == 0);
    CHECK((ext_mask & NSDragOperationDelete) == 0);

    auto *const dst_panel = [[CollectorTestPanelStub alloc] initWithDirectory:(dst_dir.string() + "/") host:env.host];
    auto validate_with = [&](FilesDraggingSource *_source, NSDragOperation _mask) {
        auto *info = [CollectorTestDraggingInfo new];
        info.draggingSource = _source;
        info.draggingSourceOperationMask = _mask;
        info.draggingPasteboard = nil;
        return DragReceiver(reinterpret_cast<PanelController *>(dst_panel),
                            reinterpret_cast<id<NSDraggingInfo>>(info),
                            -1,
                            *env.fs_man,
                            *env.host,
                            false,
                            true)
            .Validate();
    };

    CHECK(validate_with(src, NSDragOperationEvery) == NSDragOperationCopy);
    CHECK(validate_with(src, NSDragOperationCopy) == NSDragOperationCopy);
    CHECK(validate_with(src, NSDragOperationGeneric) == NSDragOperationMove);
    CHECK(validate_with(src, NSDragOperationMove) == NSDragOperationMove);
    CHECK(validate_with(src, NSDragOperationLink) == NSDragOperationLink);
    CHECK(validate_with(src, NSDragOperationCopy | NSDragOperationGeneric) == NSDragOperationLink);

    // Empty source returns None.
    FilesDraggingSource *const empty_src = [[FilesDraggingSource alloc] initWithSourceController:nil];
    empty_src.prefersCopyByDefault = true;
    CHECK(validate_with(empty_src, NSDragOperationMove) == NSDragOperationNone);

    // Read-only source falls back to Copy even when Move is requested.
    nc::vfs::ListingInput ro_input;
    ro_input.directories.reset(nc::base::variable_container<>::type::common);
    ro_input.directories[0] = "/";
    ro_input.hosts.reset(nc::base::variable_container<>::type::common);
    ro_input.hosts[0] = VFSHost::DummyHost();
    ro_input.filenames.emplace_back("readonly.txt");
    ro_input.unix_modes.emplace_back(S_IFREG | 0444);
    ro_input.unix_types.emplace_back(DT_REG);
    const auto ro_listing = VFSListing::Build(std::move(ro_input));
    FilesDraggingSource *const ro_src = [[FilesDraggingSource alloc] initWithSourceController:nil];
    ro_src.prefersCopyByDefault = true;
    [ro_src setItems:{ro_listing->Item(0)} allowExternalDrop:false];
    CHECK(validate_with(ro_src, NSDragOperationMove) == NSDragOperationCopy);
}

TEST_CASE(PREFIX "FileCollectorStorage handles 20,000 items with linear ApplyStatusUpdates, AddItems, and persistence")
{
    const TempTestDir tmp;
    const auto json_path = tmp.directory / "collector_20k.json";
    constexpr size_t kInitialCount = 20'000;
    constexpr size_t kOverlapCount = 5'000;
    constexpr size_t kExtraCount = 1'000;
    constexpr size_t kMissingCount = 100;

    std::vector<CollectedItemInput> initial_items;
    initial_items.reserve(kInitialCount);
    for( size_t i = 0; i < kInitialCount; ++i ) {
        initial_items.push_back(CollectedItemInput{
            .path = tmp.directory.string() + "dir_" + std::to_string(i % 20) + "/item_" + std::to_string(i) + ".dat",
            .is_dir = false,
            .size = i * 16,
            .status = CollectedItemStatus::Valid,
        });
    }

    FileCollectorStorage storage(json_path, "Default", true);
    const std::string cid = storage.ActiveCollectionId();

    const auto t_add0 = std::chrono::steady_clock::now();
    const auto add_res = storage.AddItems(cid, initial_items);
    const auto t_add1 = std::chrono::steady_clock::now();
    const auto add_ms = std::chrono::duration_cast<std::chrono::milliseconds>(t_add1 - t_add0).count();
    CHECK(add_res.added_count == kInitialCount);
    CHECK(add_res.duplicate_count == 0);
    CHECK(storage.TotalItemsCount() == kInitialCount);
    CHECK(add_ms < 500);

    // Re-add 5,000 overlapping + 1,000 new items; duplicate_indices must be capped at 256.
    std::vector<CollectedItemInput> second_batch;
    second_batch.reserve(kOverlapCount + kExtraCount);
    for( size_t i = 0; i < kOverlapCount; ++i )
        second_batch.push_back(initial_items[i]);
    for( size_t i = 0; i < kExtraCount; ++i ) {
        const size_t idx = kInitialCount + i;
        second_batch.push_back(CollectedItemInput{
            .path =
                tmp.directory.string() + "dir_" + std::to_string(idx % 20) + "/item_" + std::to_string(idx) + ".dat",
            .is_dir = false,
            .size = idx * 16,
            .status = CollectedItemStatus::Valid,
        });
    }
    const auto add_res2 = storage.AddItems(cid, second_batch);
    CHECK(add_res2.added_count == kExtraCount);
    CHECK(add_res2.duplicate_count == kOverlapCount);
    CHECK(add_res2.duplicate_indices.size() <= 256);
    CHECK(storage.TotalItemsCount() == kInitialCount + kExtraCount);

    // Snapshot sharing & O(1) summaries.
    const auto snap1 = storage.ActiveCollectionSnapshot();
    const auto snap2 = storage.ActiveCollectionSnapshot();
    REQUIRE(snap1 != nullptr);
    CHECK(snap1.get() == snap2.get());
    const auto summaries = storage.CollectionSummaries();
    REQUIRE(summaries.size() == 1);
    CHECK(summaries[0].item_count == kInitialCount + kExtraCount);
    CHECK(summaries[0].missing_count == 0);

    // Linear ApplyStatusUpdates across all 21,000 items (previously O(N^2) ~90s hang).
    std::vector<PathProbeResult> updates;
    updates.reserve(snap1->items.size());
    for( size_t i = 0; i < snap1->items.size(); ++i ) {
        updates.push_back(PathProbeResult{
            .path = snap1->items[i].path,
            .status = (i < kMissingCount) ? CollectedItemStatus::Missing : CollectedItemStatus::Valid,
            .is_dir = false,
            .size = snap1->items[i].size,
        });
    }

    const auto t_upd0 = std::chrono::steady_clock::now();
    CHECK(storage.ApplyStatusUpdates(cid, updates));
    const auto t_upd1 = std::chrono::steady_clock::now();
    const auto upd_ms = std::chrono::duration_cast<std::chrono::milliseconds>(t_upd1 - t_upd0).count();
    CHECK(upd_ms < 500);
    CHECK(storage.TotalMissingCount() == kMissingCount);

    // Repeating identical updates takes zero-change fast path and returns false.
    CHECK_FALSE(storage.ApplyStatusUpdates(cid, updates));

    // Compact JSON persistence roundtrip on 21,000 items.
    storage.FlushPersistence();
    FileCollectorStorage reloaded(json_path, "Default", false);
    CHECK(reloaded.TotalItemsCount() == kInitialCount + kExtraCount);
}

TEST_CASE(PREFIX "FileCollectorWatcher caps directory watches and never blocks on WatchCollection/StopWatching")
{
    const TempTestDir tmp;
    FileCollectorStorage storage(tmp.directory / "watcher_test.json", "Default", false);
    const std::string cid = storage.ActiveCollectionId();

    constexpr size_t kDirCount = 100;
    std::vector<CollectedItemInput> items;
    items.reserve(kDirCount);
    for( size_t i = 0; i < kDirCount; ++i ) {
        const auto dir = tmp.directory / ("folder_" + std::to_string(i));
        std::filesystem::create_directories(dir);
        const auto file = TouchFile(dir / "entry.txt", "x");
        items.push_back(CollectedItemInput{
            .path = file.string(),
            .is_dir = false,
            .size = 1,
            .status = CollectedItemStatus::Valid,
        });
    }
    storage.AddItems(cid, items);
    CHECK(storage.UniqueParentDirectories(cid).size() == kDirCount);

    nc::utility::FSEventsDirUpdateImpl fs_events;
    {
        FileCollectorWatcher watcher(storage, fs_events);
        const auto t0 = std::chrono::steady_clock::now();
        watcher.WatchCollection(cid);
        watcher.StopWatching();
        const auto t1 = std::chrono::steady_clock::now();
        const auto elapsed_ms = std::chrono::duration_cast<std::chrono::milliseconds>(t1 - t0).count();
        CHECK(elapsed_ms < 200);
    }
}

TEST_CASE(PREFIX "FileCollectorWatcher survives watcher destruction and delivers FSEvents updates")
{
    const TempTestDir tmp;
    const auto alpha_path = TouchFile(tmp.directory / "alpha.txt", "x");
    FileCollectorStorage storage(tmp.directory / "watcher_uaf.json", "Default", false);
    const std::string cid = storage.ActiveCollectionId();

    const std::vector<CollectedItemInput> seed = {CollectedItemInput{
        .path = alpha_path.string(),
        .is_dir = false,
        .size = 999,
        .status = CollectedItemStatus::Valid,
    }};
    storage.AddItems(cid, seed);

    nc::utility::FSEventsDirUpdateImpl fs_events;

    // Part A: destroy watchers immediately while FSEvents watches and probes are being scheduled.
    for( int i = 0; i < 5; ++i ) {
        auto doomed = std::make_unique<FileCollectorWatcher>(storage, fs_events);
        doomed->WatchCollection(cid);
        TouchFile(tmp.directory / ("churn_" + std::to_string(i) + ".txt"), "c");
        doomed.reset();
        // Churn heap allocations to expose dangling references to freed shared_ptr<State>.
        std::vector<std::string> churn;
        churn.reserve(16);
        for( int j = 0; j < 16; ++j )
            churn.emplace_back(32, static_cast<char>('a' + (j % 26)));
    }

    auto pump_until = [](const std::function<bool()> &_pred) {
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
        while( !_pred() && std::chrono::steady_clock::now() < deadline )
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
        return _pred();
    };

    // Part B: exercise real FSEvents delivery on the main queue -> debounced probe for remove and restore.
    {
        FileCollectorWatcher watcher(storage, fs_events);
        watcher.WatchCollection(cid);

        REQUIRE(pump_until([&] {
            const auto snap = storage.CollectionSnapshotById(cid);
            return snap && snap->items.size() == 1 && snap->items[0].size == 1;
        }));

        std::filesystem::remove(alpha_path);
        REQUIRE(pump_until([&] {
            const auto snap = storage.CollectionSnapshotById(cid);
            return snap && snap->MissingCount() == 1;
        }));

        TouchFile(alpha_path, "restored");
        REQUIRE(pump_until([&] {
            const auto snap = storage.CollectionSnapshotById(cid);
            return snap && snap->MissingCount() == 0 && snap->items[0].size == 8;
        }));
    }
}

@interface FileCollectorOverlay (Wave4TestAccess)
- (std::vector<VFSListingItem>)fetchValidListingItemsForIndices:(const std::vector<size_t> &)_model_indices
                                                      leadIndex:(std::optional<size_t>)_lead_index
                                                       leadItem:(VFSListingItem *)_out_lead
                                                   skippedCount:(size_t *)_out_skipped;
- (bool)handleTableKeyEvent:(NSEvent *)_event;
- (void)onQuickFilterClear:(id)_sender;
- (void)onContextRemove:(id)_sender;
- (void)teardownOverlay;
@end

TEST_CASE(PREFIX "FileCollectorStorage LoadFromDisk deduplicates short SSO paths safely")
{
    const TempTestDir tmp;
    const auto json_path = tmp.directory / "sso_paths.json";
    std::string items_json;
    for( int pass = 0; pass < 2; ++pass ) {
        for( int i = 0; i < 50; ++i ) {
            if( !items_json.empty() )
                items_json += ',';
            items_json += R"({"path":"/a/)" + std::to_string(i) + R"(","is_dir":false,"size":)" + std::to_string(i) +
                          R"(,"added_at":1})";
        }
    }
    const std::string doc = R"({"version":1,"active_id":"t1","collections":[{"id":"t1","title":"Default","items":[)" +
                            items_json + R"(]}]})";
    {
        std::ofstream ofs(json_path, std::ios::binary | std::ios::trunc);
        REQUIRE(ofs.is_open());
        ofs << doc;
    }

    FileCollectorStorage reloaded(json_path, "Default", false);
    const auto snap = reloaded.ActiveCollectionSnapshot();
    REQUIRE(snap != nullptr);
    REQUIRE(snap->items.size() == 50);
    for( size_t i = 0; i < 50; ++i ) {
        CHECK(snap->items[i].path == "/a/" + std::to_string(i));
        CHECK(snap->items[i].directory == "/a/");
        CHECK(snap->items[i].filename == std::to_string(i));
    }
}

TEST_CASE(PREFIX "FileCollectorOverlay preserves per-item directories above 256 items")
{
    const TempTestDir tmp;
    constexpr size_t kItemCount = 300;
    constexpr size_t kDirCount = 3;
    std::vector<CollectedItemInput> inputs;
    inputs.reserve(kItemCount);
    for( size_t i = 0; i < kItemCount; ++i ) {
        const auto dir = tmp.directory / ("d" + std::to_string(i % kDirCount));
        const auto file = TouchFile(dir / ("file_" + std::to_string(i) + ".txt"), "data");
        inputs.push_back(CollectedItemInput{
            .path = file.string(),
            .is_dir = false,
            .size = 4,
            .status = CollectedItemStatus::Valid,
        });
    }

    auto storage = std::make_shared<FileCollectorStorage>(tmp.directory / "multi_dir.json", "Default", false);
    storage->AddItems(storage->ActiveCollectionId(), inputs);

    CollectorSplitViewFixture fixture;
    __weak FileCollectorOverlay *weak_overlay = nil;
    @autoreleasepool {
        FileCollectorOverlay *const overlay = [[FileCollectorOverlay alloc] initWithFrame:NSMakeRect(0, 0, 480, 320)
                                                                                  storage:storage
                                                                               nativeHost:*NativeEnv().host
                                                                            themesManager:fixture.themes
                                                                                   config:fixture.config];
        weak_overlay = overlay;
        [overlay reloadAll];

        std::vector<size_t> indices(kItemCount);
        std::ranges::iota(indices, size_t{0});
        constexpr size_t kLeadIdx = 179;
        VFSListingItem lead;
        size_t skipped = 999;
        const auto listing_items = [overlay fetchValidListingItemsForIndices:indices
                                                                   leadIndex:kLeadIdx
                                                                    leadItem:&lead
                                                                skippedCount:&skipped];
        CHECK(skipped == 0);
        REQUIRE(listing_items.size() == kItemCount);
        for( size_t i = 0; i < kItemCount; ++i ) {
            const std::string expected_dir = (tmp.directory / ("d" + std::to_string(i % kDirCount))).string() + "/";
            const std::string expected_path = expected_dir + "file_" + std::to_string(i) + ".txt";
            CHECK(listing_items[i].Directory() == expected_dir);
            CHECK(listing_items[i].Path() == expected_path);
        }
        REQUIRE(static_cast<bool>(lead));
        CHECK(lead.Path() == inputs[kLeadIdx].path);
        [overlay teardownOverlay];
    }
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, false);
    CHECK(weak_overlay == nil);
}

namespace {

NSEvent *MakeKeyEvent(NSString *_chars, unsigned short _key_code, NSEventModifierFlags _mods = 0)
{
    return [NSEvent keyEventWithType:NSEventTypeKeyDown
                            location:NSZeroPoint
                       modifierFlags:_mods
                           timestamp:0
                        windowNumber:0
                             context:nil
                          characters:_chars
         charactersIgnoringModifiers:_chars
                           isARepeat:NO
                             keyCode:_key_code];
}

} // namespace

TEST_CASE(PREFIX "FileCollectorOverlay occupies full opposite panel width")
{
    const TempTestDir tmp;
    auto storage = std::make_shared<FileCollectorStorage>(tmp.directory / "width.json", "Default", false);
    CollectorSplitViewFixture fixture;
    __weak FileCollectorOverlay *weak_overlay = nil;
    @autoreleasepool {
        FilePanelMainSplitView *const split = fixture.Make(NSMakeRect(0, 0, 1000, 600));
        [split layoutSubtreeIfNeeded];
        NCPanelOverlayHost *const host = [[NCPanelOverlayHost alloc] initWithSplitView:split];
        FileCollectorOverlay *const overlay = [[FileCollectorOverlay alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)
                                                                                  storage:storage
                                                                               nativeHost:*NativeEnv().host
                                                                            themesManager:fixture.themes
                                                                                   config:fixture.config];
        weak_overlay = overlay;

        REQUIRE([host showOverlay:overlay onSide:NCPanelOverlaySideRight owner:nil transient:false]);
        [split layoutSubtreeIfNeeded];
        CHECK(split.splitRatio == Catch::Approx(0.5));
        CHECK(overlay.frame.size.width == Catch::Approx(split.subviews[1].frame.size.width));
        CHECK(overlay.frame.size.width == Catch::Approx(499.0).margin(1.0));

        [host dismissActiveOverlay];
        [split setPosition:620.0 ofDividerAtIndex:0];
        [split layoutSubtreeIfNeeded];
        const double saved_ratio = split.splitRatio;
        const double opposite_width = split.subviews[1].frame.size.width;

        REQUIRE([host showOverlay:overlay onSide:NCPanelOverlaySideRight owner:nil transient:false]);
        [split layoutSubtreeIfNeeded];
        CHECK(split.splitRatio == Catch::Approx(saved_ratio));
        CHECK(overlay.frame.size.width == Catch::Approx(opposite_width));

        [host teardownAllOverlays];
    }
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, false);
    CHECK(weak_overlay == nil);
}

TEST_CASE(PREFIX "FileCollectorOverlay quick filter, footer clean missing, backspace guard, and soft mode")
{
    const TempTestDir tmp;
    const auto f_rep = TouchFile(tmp.directory / "report_2026.pdf", "r");
    const auto f_notes = TouchFile(tmp.directory / "notes.txt", "n");
    const auto f_cn = TouchFile(tmp.directory / "报告.pdf", "c");
    const auto f_arch = TouchFile(tmp.directory / "archive" / "data.bin", "a");
    const auto f_missing = tmp.directory / "gone.txt";

    auto storage = std::make_shared<FileCollectorStorage>(tmp.directory / "qf.json", "Default", false);
    const std::string tab1 = storage->ActiveCollectionId();
    const std::vector<CollectedItemInput> seed_items = {
        {.path = f_rep.string(), .is_dir = false, .size = 1, .status = CollectedItemStatus::Valid},
        {.path = f_notes.string(), .is_dir = false, .size = 1, .status = CollectedItemStatus::Valid},
        {.path = f_cn.string(), .is_dir = false, .size = 1, .status = CollectedItemStatus::Valid},
        {.path = f_arch.string(), .is_dir = false, .size = 1, .status = CollectedItemStatus::Valid},
        {.path = f_missing.string(), .is_dir = false, .size = 1, .status = CollectedItemStatus::Missing},
    };
    storage->AddItems(tab1, seed_items);

    CollectorSplitViewFixture fixture;
    __weak FileCollectorOverlay *weak_overlay = nil;
    @autoreleasepool {
        FileCollectorOverlay *const overlay = [[FileCollectorOverlay alloc] initWithFrame:NSMakeRect(0, 0, 520, 360)
                                                                                  storage:storage
                                                                               nativeHost:*NativeEnv().host
                                                                            themesManager:fixture.themes
                                                                                   config:fixture.config];
        weak_overlay = overlay;
        [overlay reloadAll];

        NSTableView *const table = [overlay valueForKey:@"m_TableView"];
        NSView *const qf_bar = [overlay valueForKey:@"m_QuickFilterBar"];
        NSView *const tab_scroll = [overlay valueForKey:@"m_TabScrollView"];
        NSTextField *const matches_field = [overlay valueForKey:@"m_QuickFilterMatchesField"];
        NSButton *const clean_btn = [overlay valueForKey:@"m_CleanMissingButton"];
        NSButton *const clear_btn = [overlay valueForKey:@"m_ClearButton"];
        NSView *const footer_bar = [overlay valueForKey:@"m_FooterBar"];

        REQUIRE(table != nil);
        REQUIRE(qf_bar != nil);
        REQUIRE(tab_scroll != nil);
        REQUIRE(matches_field != nil);
        REQUIRE(clean_btn != nil);
        REQUIRE(clear_btn != nil);
        REQUIRE(footer_bar != nil);

        // Initial state: all 5 rows visible, inline quick-filter bar hidden, tab bar visible, Clean Missing in footer.
        CHECK(table.numberOfRows == 5);
        CHECK(qf_bar.hidden == true);
        CHECK(tab_scroll.hidden == false);
        CHECK(clean_btn.hidden == false);
        CHECK(clean_btn.superview == footer_bar);
        CHECK([clear_btn isKindOfClass:NCDestructiveButton.class]);
        CHECK(clear_btn.superview == footer_bar);
        CHECK(clear_btn.controlSize == NSControlSizeSmall);
        CHECK(clear_btn.intrinsicContentSize.height == Catch::Approx(20.0));

        // Hard filter typing "rep" -> 1 match, swaps header to inline filter bar.
        CHECK([overlay handleTableKeyEvent:MakeKeyEvent(@"r", 15)]);
        CHECK([overlay handleTableKeyEvent:MakeKeyEvent(@"e", 14)]);
        CHECK([overlay handleTableKeyEvent:MakeKeyEvent(@"p", 35)]);
        CHECK(table.numberOfRows == 1);
        CHECK(qf_bar.hidden == false);
        CHECK(tab_scroll.hidden == true);
        CHECK(matches_field.intValue == 1);

        // Backspace edits filter query instead of deleting collected items.
        CHECK([overlay handleTableKeyEvent:MakeKeyEvent(@"\x7f", 51)]);
        CHECK(table.numberOfRows == 1);
        CHECK(storage->TotalItemsCount() == 5);

        // Clearing via Backspace restores all items; an immediate extra Backspace is swallowed by the 250ms guard.
        CHECK([overlay handleTableKeyEvent:MakeKeyEvent(@"\x7f", 51)]);
        CHECK([overlay handleTableKeyEvent:MakeKeyEvent(@"\x7f", 51)]);
        CHECK(table.numberOfRows == 5);
        CHECK(qf_bar.hidden == true);
        CHECK(tab_scroll.hidden == false);
        CHECK([overlay handleTableKeyEvent:MakeKeyEvent(@"\x7f", 51)]);
        CHECK(storage->TotalItemsCount() == 5);

        // Pinyin initials match "报告.pdf", Esc clears filter.
        CHECK([overlay handleTableKeyEvent:MakeKeyEvent(@"b", 11)]);
        CHECK([overlay handleTableKeyEvent:MakeKeyEvent(@"g", 5)]);
        CHECK(table.numberOfRows == 1);
        CHECK([overlay handleTableKeyEvent:MakeKeyEvent(@"\x1b", 53)]);
        CHECK(table.numberOfRows == 5);
        CHECK(qf_bar.hidden == true);

        // Directory fallback matches "archive/data.bin".
        for( NSString *ch in @[@"a", @"r", @"c", @"h", @"i", @"v", @"e"] )
            CHECK([overlay handleTableKeyEvent:MakeKeyEvent(ch, 0)]);
        CHECK(table.numberOfRows == 1);

        auto pump_until = [](const std::function<bool()> &_pred) {
            const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{2};
            while( !_pred() && std::chrono::steady_clock::now() < deadline )
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.005, false);
            return _pred();
        };

        // Switching tabs clears active quick filter (CreateCollection activates the new tab automatically).
        const std::string tab2 = storage->CreateCollection("Second");
        CHECK(storage->ActiveCollectionId() == tab2);
        CHECK(pump_until([&] { return table.numberOfRows == 0; }));
        CHECK(qf_bar.hidden == true);
        CHECK(storage->SetActiveCollection(tab1));
        CHECK(pump_until([&] { return table.numberOfRows == 5; }));

        // Soft filtering keeps all rows visible while jumping selection across matches ("pdf" matches rows 0 and 2).
        fixture.config.Set("filePanel.quickSearch.softFiltering", true);
        REQUIRE(pump_until([&] { return [[overlay valueForKey:@"m_QuickSearchSoftFiltering"] boolValue]; }));
        CHECK([overlay handleTableKeyEvent:MakeKeyEvent(@"p", 35)]);
        CHECK([overlay handleTableKeyEvent:MakeKeyEvent(@"d", 2)]);
        CHECK([overlay handleTableKeyEvent:MakeKeyEvent(@"f", 3)]);
        CHECK(table.numberOfRows == 5);
        CHECK(matches_field.intValue == 2);
        CHECK(table.selectedRow == 0);
        CHECK([overlay handleTableKeyEvent:MakeKeyEvent(@"\uF701", 125)]); // Down arrow
        CHECK(table.selectedRow == 2);
        CHECK([overlay handleTableKeyEvent:MakeKeyEvent(@"\uF700", 126)]); // Up arrow
        CHECK(table.selectedRow == 0);
        CHECK([overlay handleTableKeyEvent:MakeKeyEvent(@"\x1b", 53)]);
        CHECK(qf_bar.hidden == true);

        [overlay teardownOverlay];
    }
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, false);
    CHECK(weak_overlay == nil);
}

TEST_CASE(PREFIX "FileCollectorOverlay clear focuses table and supports undo/redo menu validation")
{
    const TempTestDir tmp;
    const auto f1 = TouchFile(tmp.directory / "one.txt", "1");
    const auto f2 = TouchFile(tmp.directory / "two.txt", "2");

    auto storage = std::make_shared<FileCollectorStorage>(tmp.directory / "undo_focus.json", "Default", false);
    const std::string tab1 = storage->ActiveCollectionId();
    const std::vector<CollectedItemInput> seed_items = {
        {.path = f1.string(), .is_dir = false, .size = 1, .status = CollectedItemStatus::Valid},
        {.path = f2.string(), .is_dir = false, .size = 1, .status = CollectedItemStatus::Valid},
    };
    storage->AddItems(tab1, seed_items);

    CollectorSplitViewFixture fixture;
    __weak FileCollectorOverlay *weak_overlay = nil;
    @autoreleasepool {
        NSWindow *const window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 600, 400)
                                                             styleMask:NSWindowStyleMaskTitled
                                                               backing:NSBackingStoreBuffered
                                                                 defer:NO];
        window.releasedWhenClosed = NO;

        NSView *const other_view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 100, 400)];
        FileCollectorOverlay *const overlay = [[FileCollectorOverlay alloc] initWithFrame:NSMakeRect(100, 0, 500, 400)
                                                                                  storage:storage
                                                                               nativeHost:*NativeEnv().host
                                                                            themesManager:fixture.themes
                                                                                   config:fixture.config];
        weak_overlay = overlay;
        [window.contentView addSubview:other_view];
        [window.contentView addSubview:overlay];
        [overlay reloadAll];

        NSTableView *const table = [overlay valueForKey:@"m_TableView"];
        NSButton *const clear_btn = [overlay valueForKey:@"m_ClearButton"];
        REQUIRE(table != nil);
        REQUIRE(clear_btn != nil);

        const SEL undo_sel = NSSelectorFromString(@"undo:");
        const SEL redo_sel = NSSelectorFromString(@"redo:");
        NSMenuItem *const undo_item = [[NSMenuItem alloc] initWithTitle:@"Undo" action:undo_sel keyEquivalent:@"z"];
        NSMenuItem *const redo_item = [[NSMenuItem alloc] initWithTitle:@"Redo" action:redo_sel keyEquivalent:@"Z"];

        CHECK([overlay validateMenuItem:undo_item]); // AddItems pushed an undo entry
        CHECK_FALSE([overlay validateMenuItem:redo_item]);

        // Focus sits outside the collector when the user clicks Clear.
        REQUIRE([window makeFirstResponder:other_view]);
        CHECK(window.firstResponder == other_view);

        [clear_btn performClick:nil];
        CHECK(storage->TotalItemsCount() == 0);
        CHECK(window.firstResponder == table);
        CHECK([overlay validateMenuItem:undo_item]);
        CHECK_FALSE([overlay validateMenuItem:redo_item]);

        // Standard AppKit responder-chain dispatch starting from window.firstResponder (table -> overlay).
        CHECK([window.firstResponder tryToPerform:undo_sel with:nil]);
        CHECK(storage->TotalItemsCount() == 2);
        CHECK([overlay validateMenuItem:undo_item]);
        CHECK([overlay validateMenuItem:redo_item]);

        CHECK([window.firstResponder tryToPerform:redo_sel with:nil]);
        CHECK(storage->TotalItemsCount() == 0);
        CHECK([overlay validateMenuItem:undo_item]);
        CHECK_FALSE([overlay validateMenuItem:redo_item]);

        [overlay teardownOverlay];
        [window close];
    }
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, false);
    CHECK(weak_overlay == nil);
}

TEST_CASE(PREFIX "FileCollectorOverlay selected row text contrast matches emphasized state off-window")
{
    const TempTestDir tmp;
    const auto f1 = TouchFile(tmp.directory / "OnyX.dmg", "x");

    auto storage = std::make_shared<FileCollectorStorage>(tmp.directory / "contrast.json", "Default", false);
    const std::string tab1 = storage->ActiveCollectionId();
    const std::vector<CollectedItemInput> seed_items = {
        {.path = f1.string(), .is_dir = false, .size = 1, .status = CollectedItemStatus::Valid},
    };
    storage->AddItems(tab1, seed_items);

    CollectorSplitViewFixture fixture;
    __weak FileCollectorOverlay *weak_overlay = nil;
    @autoreleasepool {
        FileCollectorOverlay *const overlay = [[FileCollectorOverlay alloc] initWithFrame:NSMakeRect(0, 0, 500, 300)
                                                                                  storage:storage
                                                                               nativeHost:*NativeEnv().host
                                                                            themesManager:fixture.themes
                                                                                   config:fixture.config];
        weak_overlay = overlay;
        [overlay reloadAll];

        NSTableView *const table = [overlay valueForKey:@"m_TableView"];
        REQUIRE(table != nil);
        REQUIRE(table.numberOfRows == 1);
        REQUIRE(table.tableColumns.count == 1);

        NSTableRowView *const rv = [table.delegate tableView:table rowViewForRow:0];
        NSTableCellView *const cell = static_cast<NSTableCellView *>([table.delegate tableView:table
                                                                            viewForTableColumn:table.tableColumns[0]
                                                                                           row:0]);
        REQUIRE(rv != nil);
        REQUIRE(cell != nil);
        REQUIRE(rv.window == nil);

        rv.selected = YES;
        rv.emphasized = YES;
        CHECK(rv.interiorBackgroundStyle == NSBackgroundStyleEmphasized);

        [rv addSubview:cell];
        NSTextField *const name_field = [cell valueForKey:@"m_NameField"];
        REQUIRE(name_field != nil);
        CHECK(cell.backgroundStyle == NSBackgroundStyleEmphasized);
        NSColor *const emp_color = [name_field.attributedStringValue attribute:NSForegroundColorAttributeName
                                                                       atIndex:0
                                                                effectiveRange:nullptr];
        CHECK([emp_color isEqual:NSColor.alternateSelectedControlTextColor]);

        rv.emphasized = NO;
        CHECK(rv.interiorBackgroundStyle == NSBackgroundStyleNormal);
        CHECK(cell.backgroundStyle == NSBackgroundStyleNormal);
        NSColor *const norm_color = [name_field.attributedStringValue attribute:NSForegroundColorAttributeName
                                                                        atIndex:0
                                                                 effectiveRange:nullptr];
        CHECK([norm_color isEqual:NSColor.labelColor]);

        rv.emphasized = YES;
        CHECK(rv.interiorBackgroundStyle == NSBackgroundStyleEmphasized);
        CHECK(cell.backgroundStyle == NSBackgroundStyleEmphasized);
        NSColor *const re_emp_color = [name_field.attributedStringValue attribute:NSForegroundColorAttributeName
                                                                          atIndex:0
                                                                   effectiveRange:nullptr];
        CHECK([re_emp_color isEqual:NSColor.alternateSelectedControlTextColor]);

        rv.selected = NO;
        CHECK(rv.interiorBackgroundStyle == NSBackgroundStyleNormal);
        CHECK(cell.backgroundStyle == NSBackgroundStyleNormal);
        NSColor *const desel_color = [name_field.attributedStringValue attribute:NSForegroundColorAttributeName
                                                                         atIndex:0
                                                                  effectiveRange:nullptr];
        CHECK([desel_color isEqual:NSColor.labelColor]);

        [overlay teardownOverlay];
    }
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, false);
    CHECK(weak_overlay == nil);
}

TEST_CASE(PREFIX "FileCollectorOverlay copy action validates selection and writes URLs to pasteboard")
{
    const TempTestDir tmp;
    const auto f_valid = TouchFile(tmp.directory / "valid.txt", "abc");
    const auto f_missing = tmp.directory / "missing.txt";

    auto storage = std::make_shared<FileCollectorStorage>(tmp.directory / "copy_test.json", "Default", false);
    const std::vector<CollectedItemInput> seed_items = {
        {.path = f_valid.string(), .is_dir = false, .size = 3, .status = CollectedItemStatus::Valid},
        {.path = f_missing.string(), .is_dir = false, .size = 1, .status = CollectedItemStatus::Missing},
    };
    storage->AddItems(storage->ActiveCollectionId(), seed_items);

    NSPasteboard *const pb = NSPasteboard.generalPasteboard;
    NSMutableArray<NSPasteboardItem *> *const saved_items = [NSMutableArray array];
    for( NSPasteboardItem *const item in pb.pasteboardItems ?: @[] ) {
        NSPasteboardItem *const copy = [[NSPasteboardItem alloc] init];
        for( NSPasteboardType type in item.types ) {
            if( NSData *const data = [item dataForType:type] )
                [copy setData:data forType:type];
        }
        [saved_items addObject:copy];
    }

    CollectorSplitViewFixture fixture;
    __weak FileCollectorOverlay *weak_overlay = nil;
    @autoreleasepool {
        NSWindow *const window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 500, 320)
                                                             styleMask:NSWindowStyleMaskTitled
                                                               backing:NSBackingStoreBuffered
                                                                 defer:NO];
        window.releasedWhenClosed = NO;

        FileCollectorOverlay *const overlay = [[FileCollectorOverlay alloc] initWithFrame:NSMakeRect(0, 0, 500, 320)
                                                                                  storage:storage
                                                                               nativeHost:*NativeEnv().host
                                                                            themesManager:fixture.themes
                                                                                   config:fixture.config];
        weak_overlay = overlay;
        [window.contentView addSubview:overlay];
        [overlay reloadAll];

        NSTableView *const table = [overlay valueForKey:@"m_TableView"];
        REQUIRE(table != nil);
        REQUIRE(table.numberOfRows == 2);
        REQUIRE([window makeFirstResponder:table]);

        NSMenuItem *const copy_item = [[NSMenuItem alloc] initWithTitle:@"Copy"
                                                                 action:@selector(copy:)
                                                          keyEquivalent:@"c"];

        // Empty selection -> copy: disabled
        [table deselectAll:nil];
        CHECK_FALSE([overlay validateMenuItem:copy_item]);

        // Only missing item selected -> copy: disabled
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:1] byExtendingSelection:false];
        CHECK_FALSE([overlay validateMenuItem:copy_item]);

        // Valid item selected -> copy: enabled and writes file URL via responder chain
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:false];
        CHECK([overlay validateMenuItem:copy_item]);
        [pb clearContents];
        CHECK([window.firstResponder tryToPerform:@selector(copy:) with:nil]);
        NSArray *const urls = [pb readObjectsForClasses:@[NSURL.class] options:nil];
        CHECK(urls.count == 1);
        if( urls.count == 1 ) {
            NSURL *const copied_url = urls.firstObject;
            CHECK(copied_url.isFileURL);
            CHECK(std::string{copied_url.path.UTF8String} == f_valid.string());
        }

        [overlay teardownOverlay];
        [window close];
    }

    [pb clearContents];
    if( saved_items.count > 0 )
        [pb writeObjects:saved_items];

    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, false);
    CHECK(weak_overlay == nil);
}

TEST_CASE(PREFIX
          "FileCollectorOverlay find action, custom shortcuts, Cmd+Backspace focus guard, and context remove undo")
{
    const TempTestDir tmp;
    const auto f1 = TouchFile(tmp.directory / "first.txt", "1");
    const auto f2 = TouchFile(tmp.directory / "second.txt", "2");
    const auto f3 = TouchFile(tmp.directory / "third.txt", "3");

    auto storage = std::make_shared<FileCollectorStorage>(tmp.directory / "shortcuts_test.json", "Default", false);
    const std::vector<CollectedItemInput> seed_items = {
        {.path = f1.string(), .is_dir = false, .size = 1, .status = CollectedItemStatus::Valid},
        {.path = f2.string(), .is_dir = false, .size = 1, .status = CollectedItemStatus::Valid},
        {.path = f3.string(), .is_dir = false, .size = 1, .status = CollectedItemStatus::Valid},
    };
    storage->AddItems(storage->ActiveCollectionId(), seed_items);

    CollectorSplitViewFixture fixture;
    __weak FileCollectorOverlay *weak_overlay = nil;
    @autoreleasepool {
        NSWindow *const window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 560, 360)
                                                             styleMask:NSWindowStyleMaskTitled
                                                               backing:NSBackingStoreBuffered
                                                                 defer:NO];
        window.releasedWhenClosed = NO;

        NSView *const other_view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 60, 360)];
        FileCollectorOverlay *const overlay = [[FileCollectorOverlay alloc] initWithFrame:NSMakeRect(60, 0, 500, 360)
                                                                                  storage:storage
                                                                               nativeHost:*NativeEnv().host
                                                                            themesManager:fixture.themes
                                                                                   config:fixture.config];
        weak_overlay = overlay;
        [window.contentView addSubview:other_view];
        [window.contentView addSubview:overlay];
        [overlay reloadAll];

        NSTableView *const table = [overlay valueForKey:@"m_TableView"];
        NSView *const qf_bar = [overlay valueForKey:@"m_QuickFilterBar"];
        NSTextField *const qf_field = [overlay valueForKey:@"m_QuickFilterField"];
        NSStackView *const tab_stack = [overlay valueForKey:@"m_TabStackView"];
        REQUIRE(table != nil);
        REQUIRE(qf_bar != nil);
        REQUIRE(qf_field != nil);
        REQUIRE(tab_stack != nil);
        REQUIRE(table.numberOfRows == 3);

        // 1. onMainMenuPerformFindAction: validates YES and activates quick filter via responder chain
        const SEL find_sel = NSSelectorFromString(@"onMainMenuPerformFindAction:");
        NSMenuItem *const find_item = [[NSMenuItem alloc] initWithTitle:@"Find..." action:find_sel keyEquivalent:@"f"];
        CHECK([overlay validateMenuItem:find_item]);
        REQUIRE([window makeFirstResponder:table]);
        CHECK([window.firstResponder tryToPerform:find_sel with:nil]);
        CHECK(qf_bar.hidden == false);
        CHECK(window.firstResponder != table);

        // 2. Cmd+Backspace while editing quick filter must NOT be hijacked or remove items
        NSEvent *const cmd_bs = MakeKeyEvent(@"\x7f", 51, NSEventModifierFlagCommand);
        CHECK_FALSE([overlay performKeyEquivalent:cmd_bs]);
        CHECK(storage->TotalItemsCount() == 3);

        // Dismiss quick filter back to table
        [overlay onQuickFilterClear:nil];
        CHECK(qf_bar.hidden == true);
        CHECK(window.firstResponder == table);

        // 3. Cmd+Backspace while renaming a tab must NOT be hijacked or remove items
        NSView *const first_pill = tab_stack.arrangedSubviews.firstObject;
        REQUIRE(first_pill != nil);
        const SEL begin_rename_sel = NSSelectorFromString(@"beginRename");
        REQUIRE([first_pill respondsToSelector:begin_rename_sel]);
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:false];
        reinterpret_cast<void (*)(id, SEL)>(objc_msgSend)(first_pill, begin_rename_sel);
        REQUIRE(window.firstResponder != table);
        CHECK_FALSE([overlay performKeyEquivalent:cmd_bs]);
        CHECK(storage->TotalItemsCount() == 3);

        // 4. Default Cmd+F via performKeyEquivalent: activates quick filter
        REQUIRE([window makeFirstResponder:table]);
        NSEvent *const cmd_f = MakeKeyEvent(@"f", 3, NSEventModifierFlagCommand);
        CHECK([overlay performKeyEquivalent:cmd_f]);
        CHECK(qf_bar.hidden == false);

        // 5. Custom menu.file.find override (Option+Cmd+F) is honored and Cmd+F is no longer hijacked
        nc::config::Value overrides{nc::config::kObjectType};
        overrides.AddMember("menu.file.find", nc::config::Value("⌥⌘f"));
        overrides.AddMember("menu.command.move_to_trash", nc::config::Value("⌘d"));
        fixture.config.Set("hotkeyOverrides_v1", overrides);

        [overlay onQuickFilterClear:nil];
        REQUIRE([window makeFirstResponder:table]);
        CHECK_FALSE([overlay performKeyEquivalent:cmd_f]);
        CHECK(qf_bar.hidden == true);
        NSEvent *const opt_cmd_f = MakeKeyEvent(@"f", 3, NSEventModifierFlagOption | NSEventModifierFlagCommand);
        CHECK([overlay performKeyEquivalent:opt_cmd_f]);
        CHECK(qf_bar.hidden == false);

        // 6. Cmd+Backspace with table focused & no selection consumes event without deleting
        [overlay onQuickFilterClear:nil];
        REQUIRE([window makeFirstResponder:table]);
        [table deselectAll:nil];
        CHECK([overlay performKeyEquivalent:cmd_bs]);
        CHECK(storage->TotalItemsCount() == 3);

        // 7. Cmd+Backspace with table focused & row selected removes item and allows Cmd+Z Undo
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:false];
        CHECK([overlay performKeyEquivalent:cmd_bs]);
        CHECK(storage->TotalItemsCount() == 2);
        CHECK(window.firstResponder == table);
        CHECK([window.firstResponder tryToPerform:NSSelectorFromString(@"undo:") with:nil]);
        CHECK(storage->TotalItemsCount() == 3);

        // 8. Custom menu.command.move_to_trash override (Cmd+D) removes selected item when table focused
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:false];
        NSEvent *const cmd_d = MakeKeyEvent(@"d", 2, NSEventModifierFlagCommand);
        CHECK([overlay performKeyEquivalent:cmd_d]);
        CHECK(storage->TotalItemsCount() == 2);
        CHECK([window.firstResponder tryToPerform:NSSelectorFromString(@"undo:") with:nil]);
        CHECK(storage->TotalItemsCount() == 3);

        // 9. onContextRemove: restores first responder to table so Undo works immediately
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:1] byExtendingSelection:false];
        REQUIRE([window makeFirstResponder:other_view]);
        CHECK(window.firstResponder == other_view);
        [overlay onContextRemove:nil];
        CHECK(storage->TotalItemsCount() == 2);
        CHECK(window.firstResponder == table);
        CHECK([window.firstResponder tryToPerform:NSSelectorFromString(@"undo:") with:nil]);
        CHECK(storage->TotalItemsCount() == 3);

        // 10. handleTableKeyEvent: no longer intercepts dead Command shortcuts
        CHECK_FALSE([overlay handleTableKeyEvent:MakeKeyEvent(@"z", 6, NSEventModifierFlagCommand)]);
        CHECK_FALSE([overlay handleTableKeyEvent:MakeKeyEvent(@"c", 8, NSEventModifierFlagCommand)]);
        CHECK_FALSE([overlay handleTableKeyEvent:MakeKeyEvent(@"a", 0, NSEventModifierFlagCommand)]);
        CHECK_FALSE([overlay handleTableKeyEvent:cmd_f]);
        CHECK_FALSE([overlay handleTableKeyEvent:cmd_bs]);
        CHECK(storage->TotalItemsCount() == 3);
        CHECK(qf_bar.hidden == true);

        [overlay teardownOverlay];
        [window close];
    }
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, false);
    CHECK(weak_overlay == nil);
}

TEST_CASE(PREFIX "keeps at most one hovered row across hover moves, live scroll, reload, and reuse")
{
    const TempTestDir tmp;
    auto storage = std::make_shared<FileCollectorStorage>(tmp.directory / "hover.json", "Default", false);
    const auto tab_id = storage->ActiveCollectionId();
    std::vector<CollectedItemInput> items;
    items.reserve(15);
    for( int i = 0; i < 15; ++i ) {
        items.push_back({
            .path = "/tmp/nc_hover_test_" + std::to_string(i) + ".txt",
            .is_dir = false,
            .size = static_cast<uint64_t>(100 + i),
            .status = CollectedItemStatus::Valid,
        });
    }
    storage->AddItems(tab_id, items);

    CollectorSplitViewFixture fixture;
    __weak FileCollectorOverlay *weak_overlay = nil;
    @autoreleasepool {
        FileCollectorOverlay *const overlay = [[FileCollectorOverlay alloc] initWithFrame:NSMakeRect(0, 0, 520, 360)
                                                                                  storage:storage
                                                                               nativeHost:*NativeEnv().host
                                                                            themesManager:fixture.themes
                                                                                   config:fixture.config];
        weak_overlay = overlay;
        NSWindow *const window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 520, 360)
                                                             styleMask:NSWindowStyleMaskTitled
                                                               backing:NSBackingStoreBuffered
                                                                 defer:NO];
        window.releasedWhenClosed = NO;
        [window.contentView addSubview:overlay];
        overlay.frame = window.contentView.bounds;
        [overlay reloadAll];
        [window.contentView layoutSubtreeIfNeeded];

        NSTableView *const table = [overlay valueForKey:@"m_TableView"];
        REQUIRE(table != nil);
        [table updateTrackingAreas];
        REQUIRE(table.numberOfRows == 15);
        CHECK(table.trackingAreas.count >= 1);

        auto cell_at = [&](NSInteger row) -> NSView * { return [table viewAtColumn:0 row:row makeIfNecessary:false]; };
        auto set_hovered = [&](NSInteger row) {
            reinterpret_cast<void (*)(id, SEL, NSInteger)>(objc_msgSend)(
                table, NSSelectorFromString(@"setHoveredRow:"), row);
        };
        auto get_hovered = [&]() -> NSInteger {
            return reinterpret_cast<NSInteger (*)(id, SEL)>(objc_msgSend)(table, NSSelectorFromString(@"hoveredRow"));
        };
        auto remove_button = [](NSView *cell) -> NSButton * { return [cell valueForKey:@"m_RemoveButton"]; };
        auto size_field = [](NSView *cell) -> NSTextField * { return [cell valueForKey:@"m_SizeField"]; };

        const NSRange vis = [table rowsInRect:table.visibleRect];
        REQUIRE(vis.length >= 5);

        // No cell view may own a custom hover tracking area (AppKit may still attach an internal toolTip area).
        for( NSInteger r = 0; r < static_cast<NSInteger>(vis.length); ++r ) {
            NSView *const cell = cell_at(r);
            REQUIRE(cell != nil);
            for( NSTrackingArea *ta in cell.trackingAreas )
                CHECK(ta.owner != cell);
            CHECK(remove_button(cell).hidden == true);
            CHECK(size_field(cell).hidden == false);
        }

        // Moving hover across rows 0..4 leaves only the active row showing the remove button.
        for( NSInteger active = 0; active < 5; ++active ) {
            set_hovered(active);
            CHECK(get_hovered() == active);
            for( NSInteger r = 0; r < static_cast<NSInteger>(vis.length); ++r ) {
                NSView *const cell = cell_at(r);
                REQUIRE(cell != nil);
                CHECK(remove_button(cell).hidden == (r != active));
                CHECK(size_field(cell).hidden == (r == active));
            }
        }

        // Live scroll clears hover and suppresses remove buttons until scrolling ends.
        NSScrollView *const scroll = table.enclosingScrollView;
        REQUIRE(scroll != nil);
        [NSNotificationCenter.defaultCenter postNotificationName:NSScrollViewWillStartLiveScrollNotification
                                                          object:scroll];
        CHECK(get_hovered() == -1);
        for( NSInteger r = 0; r < static_cast<NSInteger>(vis.length); ++r ) {
            NSView *const cell = cell_at(r);
            REQUIRE(cell != nil);
            CHECK(remove_button(cell).hidden == true);
            CHECK(size_field(cell).hidden == false);
        }
        [NSNotificationCenter.defaultCenter postNotificationName:NSScrollViewDidEndLiveScrollNotification
                                                          object:scroll];

        // Window resign key clears active hover.
        set_hovered(2);
        CHECK(get_hovered() == 2);
        [NSNotificationCenter.defaultCenter postNotificationName:NSWindowDidResignKeyNotification object:window];
        CHECK(get_hovered() == -1);
        CHECK(remove_button(cell_at(2)).hidden == true);
        CHECK(size_field(cell_at(2)).hidden == false);

        // Reload clears hover cleanly so no reused cell keeps a stuck remove button.
        set_hovered(1);
        CHECK(get_hovered() == 1);
        [table reloadData];
        [window.contentView layoutSubtreeIfNeeded];
        CHECK(get_hovered() == -1);
        for( NSInteger r = 0; r < static_cast<NSInteger>(vis.length); ++r ) {
            NSView *const cell = cell_at(r);
            if( cell == nil )
                continue;
            CHECK(remove_button(cell).hidden == true);
            CHECK(size_field(cell).hidden == false);
        }

        [overlay teardownOverlay];
        [window close];
    }
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, false);
    CHECK(weak_overlay == nil);
}

TEST_CASE(PREFIX "draggingEnded: and draggingExited: clear hover and drop border without throwing")
{
    const TempTestDir tmp;
    auto storage = std::make_shared<FileCollectorStorage>(tmp.directory / "drag_end.json", "Default", false);
    const auto tab_id = storage->ActiveCollectionId();
    std::vector<CollectedItemInput> items;
    items.reserve(3);
    for( int i = 0; i < 3; ++i ) {
        items.push_back({
            .path = "/tmp/nc_drag_end_test_" + std::to_string(i) + ".txt",
            .is_dir = false,
            .size = static_cast<uint64_t>(100 + i),
            .status = CollectedItemStatus::Valid,
        });
    }
    storage->AddItems(tab_id, items);

    CollectorSplitViewFixture fixture;
    __weak FileCollectorOverlay *weak_overlay = nil;
    @autoreleasepool {
        FileCollectorOverlay *const overlay = [[FileCollectorOverlay alloc] initWithFrame:NSMakeRect(0, 0, 520, 360)
                                                                                  storage:storage
                                                                               nativeHost:*NativeEnv().host
                                                                            themesManager:fixture.themes
                                                                                   config:fixture.config];
        weak_overlay = overlay;
        NSWindow *const window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 520, 360)
                                                             styleMask:NSWindowStyleMaskTitled
                                                               backing:NSBackingStoreBuffered
                                                                 defer:NO];
        window.releasedWhenClosed = NO;
        [window.contentView addSubview:overlay];
        overlay.frame = window.contentView.bounds;
        [overlay reloadAll];
        [window.contentView layoutSubtreeIfNeeded];

        NSTableView *const table = [overlay valueForKey:@"m_TableView"];
        NSView *const drop_border = [overlay valueForKey:@"m_DropBorderView"];
        REQUIRE(table != nil);
        REQUIRE(drop_border != nil);

        auto set_hovered = [&](NSInteger row) {
            reinterpret_cast<void (*)(id, SEL, NSInteger)>(objc_msgSend)(
                table, NSSelectorFromString(@"setHoveredRow:"), row);
        };
        auto get_hovered = [&]() -> NSInteger {
            return reinterpret_cast<NSInteger (*)(id, SEL)>(objc_msgSend)(table, NSSelectorFromString(@"hoveredRow"));
        };

        set_hovered(1);
        [drop_border setValue:@YES forKey:@"active"];
        CHECK(get_hovered() == 1);
        CHECK([[drop_border valueForKey:@"active"] boolValue] == true);

        const id<NSDraggingDestination> dest = table;
        auto *const drag_info = [CollectorTestDraggingInfo new];

        bool ended_threw = false;
        @try {
            [dest draggingEnded:reinterpret_cast<id<NSDraggingInfo>>(drag_info)];
        } @catch( NSException * ) {
            ended_threw = true;
        }
        CHECK_FALSE(ended_threw);
        CHECK(get_hovered() == -1);
        CHECK([[drop_border valueForKey:@"active"] boolValue] == false);

        set_hovered(2);
        [drop_border setValue:@YES forKey:@"active"];
        CHECK(get_hovered() == 2);
        CHECK([[drop_border valueForKey:@"active"] boolValue] == true);

        bool exited_threw = false;
        @try {
            [dest draggingExited:nil];
        } @catch( NSException * ) {
            exited_threw = true;
        }
        CHECK_FALSE(exited_threw);
        CHECK(get_hovered() == -1);
        CHECK([[drop_border valueForKey:@"active"] boolValue] == false);

        [overlay teardownOverlay];
        [window close];
    }
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, false);
    CHECK(weak_overlay == nil);
}

TEST_CASE(PREFIX "tab pill menu disables autoenablesItems, new tab enters rename, row hover has no constraint "
                 "conflict, and cross-tab drag copies")
{
    const TempTestDir tmp;
    const auto sample_file = TouchFile(tmp.directory / "sample_cross_tab.txt", "hello");
    auto storage = std::make_shared<FileCollectorStorage>(tmp.directory / "commit2.json", "Default", false);
    const std::string tab_a = storage->ActiveCollectionId();

    CollectorSplitViewFixture fixture;
    __weak FileCollectorOverlay *weak_overlay = nil;
    @autoreleasepool {
        FileCollectorOverlay *const overlay = [[FileCollectorOverlay alloc] initWithFrame:NSMakeRect(0, 0, 520, 360)
                                                                                  storage:storage
                                                                               nativeHost:*NativeEnv().host
                                                                            themesManager:fixture.themes
                                                                                   config:fixture.config];
        weak_overlay = overlay;
        NSWindow *const window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 520, 360)
                                                             styleMask:NSWindowStyleMaskTitled
                                                               backing:NSBackingStoreBuffered
                                                                 defer:NO];
        window.releasedWhenClosed = NO;
        [window.contentView addSubview:overlay];
        overlay.frame = window.contentView.bounds;
        [overlay reloadAll];
        [window.contentView layoutSubtreeIfNeeded];

        auto pump_until = [](const std::function<bool()> &_pred) {
            const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
            while( !_pred() && std::chrono::steady_clock::now() < deadline )
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
            return _pred();
        };

        // 1. Empty single tab context menu disables autoenablesItems so disabled items stay disabled after update.
        NSStackView *const tab_stack = [overlay valueForKey:@"m_TabStackView"];
        REQUIRE(tab_stack != nil);
        REQUIRE(tab_stack.arrangedSubviews.count == 1);
        NSView *const default_pill = tab_stack.arrangedSubviews[0];
        NSEvent *const menu_ev = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown
                                                    location:NSZeroPoint
                                               modifierFlags:0
                                                   timestamp:0
                                                windowNumber:window.windowNumber
                                                     context:nil
                                                 eventNumber:0
                                                  clickCount:1
                                                    pressure:1.0];
        NSMenu *const menu = [default_pill menuForEvent:menu_ev];
        REQUIRE(menu != nil);
        CHECK_FALSE(menu.autoenablesItems);
        [menu update];
        int disabled_count = 0;
        for( NSMenuItem *item in menu.itemArray ) {
            if( !item.isSeparatorItem && !item.isEnabled )
                ++disabled_count;
        }
        CHECK(disabled_count == 4);

        // 2. onCreateCollection: enters rename on the NEW pill, not Default.
        reinterpret_cast<void (*)(id, SEL, id)>(objc_msgSend)(
            overlay, NSSelectorFromString(@"onCreateCollection:"), nil);
        REQUIRE(pump_until([&] { return tab_stack.arrangedSubviews.count == 2; }));
        NSView *const new_pill = tab_stack.arrangedSubviews[1];
        NSTextField *const default_rename = [default_pill valueForKey:@"m_RenameField"];
        NSTextField *const new_rename = [new_pill valueForKey:@"m_RenameField"];
        REQUIRE(default_rename != nil);
        REQUIRE(new_rename != nil);
        CHECK(default_rename.hidden == true);
        CHECK(new_rename.hidden == false);
        const std::string tab_b = [[new_pill valueForKey:@"collectionId"] UTF8String];
        REQUIRE(tab_b != tab_a);

        // 3. NCFileCollectorRowCellView hover false -> true -> false never activates conflicting trailing constraints.
        const std::vector<CollectedItemInput> tab_a_items = {CollectedItemInput{
            .path = sample_file.string(), .is_dir = false, .size = 5, .status = CollectedItemStatus::Valid}};
        storage->AddItems(tab_a, tab_a_items);
        storage->SetActiveCollection(tab_a);
        REQUIRE(pump_until([&] {
            NSTableView *const tv = [overlay valueForKey:@"m_TableView"];
            return tv.numberOfRows == 1;
        }));
        NSTableView *const table = [overlay valueForKey:@"m_TableView"];
        [window.contentView layoutSubtreeIfNeeded];
        NSView *const cell = [table viewAtColumn:0 row:0 makeIfNecessary:true];
        REQUIRE(cell != nil);
        NSLayoutConstraint *const dir_to_edge = [cell valueForKey:@"m_DirTrailingToEdge"];
        NSLayoutConstraint *const dir_to_remove = [cell valueForKey:@"m_DirTrailingToRemove"];
        REQUIRE(dir_to_edge != nil);
        REQUIRE(dir_to_remove != nil);
        CHECK(dir_to_edge.active);
        CHECK_FALSE(dir_to_remove.active);
        auto set_hovered = [&](NSInteger row) {
            reinterpret_cast<void (*)(id, SEL, NSInteger)>(objc_msgSend)(
                table, NSSelectorFromString(@"setHoveredRow:"), row);
        };
        set_hovered(0);
        CHECK_FALSE(dir_to_edge.active);
        CHECK(dir_to_remove.active);
        set_hovered(-1);
        CHECK(dir_to_edge.active);
        CHECK_FALSE(dir_to_remove.active);

        // 4. Cross-tab drag after switching m_ActiveId from tab_a to tab_b returns Copy and adds items to tab_b.
        const auto listing = NativeEnv().host->FetchSingleItemListing(sample_file.c_str(), 0);
        REQUIRE(listing.has_value());
        FilesDraggingSource *const src = [[FilesDraggingSource alloc] initWithSourceController:nil];
        [src setItems:{(*listing)->Item(0)} allowExternalDrop:true];
        [overlay setValue:src forKey:@"m_ActiveDragSource"];
        CppIvarRef<std::string>(overlay, "m_ActiveDragCollectionId") = tab_a;

        storage->SetActiveCollection(tab_b);
        REQUIRE(pump_until([&] { return CppIvarRef<std::string>(overlay, "m_ActiveId") == tab_b; }));

        NSPasteboard *const pb = [NSPasteboard pasteboardWithUniqueName];
        [pb clearContents];
        NSURL *const file_url = [NSURL fileURLWithFileSystemRepresentation:sample_file.c_str()
                                                               isDirectory:false
                                                             relativeToURL:nil];
        REQUIRE([pb writeObjects:@[file_url]]);
        auto *const info = [CollectorTestDraggingInfo new];
        info.draggingSource = src;
        info.draggingPasteboard = pb;
        info.draggingSourceOperationMask = NSDragOperationEvery;

        const id<NSTableViewDataSource> ds = reinterpret_cast<id<NSTableViewDataSource>>(overlay);
        CHECK([ds tableView:table
                           validateDrop:reinterpret_cast<id<NSDraggingInfo>>(info)
                            proposedRow:0
                  proposedDropOperation:NSTableViewDropAbove] == NSDragOperationCopy);
        CHECK([overlay draggingEntered:reinterpret_cast<id<NSDraggingInfo>>(info)] == NSDragOperationCopy);
        CHECK([ds tableView:table
                 acceptDrop:reinterpret_cast<id<NSDraggingInfo>>(info)
                        row:0
              dropOperation:NSTableViewDropOn]);
        CHECK(src.handledLocally == true);
        const auto snap_b = storage->CollectionSnapshotById(tab_b);
        REQUIRE(snap_b != nullptr);
        CHECK(snap_b->items.size() == 1);
        CHECK(snap_b->items[0].path == sample_file.string());
        [pb releaseGlobally];

        [overlay teardownOverlay];
        [window close];
    }
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, false);
    CHECK(weak_overlay == nil);
}

TEST_CASE(PREFIX "tab bar scrolls horizontally on overflow, shows edge fade mask, tracks off-screen missing dot, and "
                 "builds overflow menu")
{
    const TempTestDir tmp;
    auto storage = std::make_shared<FileCollectorStorage>(tmp.directory / "tabbar_overflow.json", "Default", false);
    const std::string default_id = storage->ActiveCollectionId();

    CollectorSplitViewFixture fixture;
    __weak FileCollectorOverlay *weak_overlay = nil;
    @autoreleasepool {
        FileCollectorOverlay *const overlay = [[FileCollectorOverlay alloc] initWithFrame:NSMakeRect(0, 0, 420, 360)
                                                                                  storage:storage
                                                                               nativeHost:*NativeEnv().host
                                                                            themesManager:fixture.themes
                                                                                   config:fixture.config];
        weak_overlay = overlay;
        NSWindow *const window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 420, 360)
                                                             styleMask:NSWindowStyleMaskTitled
                                                               backing:NSBackingStoreBuffered
                                                                 defer:NO];
        window.releasedWhenClosed = NO;
        [window.contentView addSubview:overlay];
        overlay.frame = window.contentView.bounds;
        [overlay reloadAll];
        [window.contentView layoutSubtreeIfNeeded];

        auto pump_until = [](const std::function<bool()> &_pred) {
            const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
            while( !_pred() && std::chrono::steady_clock::now() < deadline )
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
            return _pred();
        };

        NSScrollView *const tab_scroll = [overlay valueForKey:@"m_TabScrollView"];
        NSStackView *const tab_stack = [overlay valueForKey:@"m_TabStackView"];
        NSButton *const overflow_btn = [overlay valueForKey:@"m_OverflowTabsButton"];
        NSView *const overflow_dot = [overlay valueForKey:@"m_OverflowMissingDot"];
        NSLayoutConstraint *const overflow_width = [overlay valueForKey:@"m_OverflowWidthConstraint"];
        REQUIRE(tab_scroll != nil);
        REQUIRE(tab_stack != nil);
        REQUIRE(overflow_btn != nil);
        REQUIRE(overflow_dot != nil);
        REQUIRE(overflow_width != nil);

        // 1. Single tab: no overflow button, no fade mask, offset at 0.
        CHECK(tab_stack.arrangedSubviews.count == 1);
        CHECK(overflow_btn.hidden == true);
        CHECK(overflow_width.constant == Catch::Approx(0.0).margin(0.1));
        CHECK(tab_scroll.layer.mask == nil);
        CHECK(tab_scroll.contentView.bounds.origin.x == Catch::Approx(0.0).margin(0.1));

        // 2. Create 10 more tabs (11 total): overflow visible, newest tab scrolled into view & in rename.
        for( NSUInteger i = 0; i < 10; ++i ) {
            reinterpret_cast<void (*)(id, SEL, id)>(objc_msgSend)(
                overlay, NSSelectorFromString(@"onCreateCollection:"), nil);
            REQUIRE(pump_until([&] { return tab_stack.arrangedSubviews.count == i + 2; }));
        }
        NSView *const last_pill = tab_stack.arrangedSubviews.lastObject;
        REQUIRE(last_pill != nil);
        REQUIRE(tab_scroll.documentView != nil);
        const NSRect last_rect_immediate = [tab_scroll.documentView convertRect:last_pill.bounds fromView:last_pill];
        CHECK(NSMaxX(last_rect_immediate) <= NSMaxX(tab_scroll.contentView.bounds) + 1.0);
        [window.contentView layoutSubtreeIfNeeded];

        CHECK(overflow_btn.hidden == false);
        CHECK(overflow_width.constant == Catch::Approx(22.0).margin(0.1));
        CHECK(tab_scroll.documentView.bounds.size.width > tab_scroll.contentView.bounds.size.width);
        CHECK(tab_scroll.contentView.bounds.origin.x > 0.0);
        CHECK(tab_scroll.layer.mask != nil);

        const NSRect last_rect = [tab_scroll.documentView convertRect:last_pill.bounds fromView:last_pill];
        CHECK(NSMaxX(last_rect) <= NSMaxX(tab_scroll.contentView.bounds) + 1.0);
        NSTextField *const last_rename = [last_pill valueForKey:@"m_RenameField"];
        REQUIRE(last_rename != nil);
        CHECK(last_rename.hidden == false);
        const std::string tab_11_id = [[last_pill valueForKey:@"collectionId"] UTF8String];

        // 3. Explicit scroll offset persists across layout passes.
        reinterpret_cast<void (*)(id, SEL, CGFloat)>(objc_msgSend)(
            tab_scroll, NSSelectorFromString(@"scrollToHorizontalOffset:"), 50.0);
        CHECK(tab_scroll.contentView.bounds.origin.x == Catch::Approx(50.0).margin(0.5));
        [window.contentView layoutSubtreeIfNeeded];
        CHECK(tab_scroll.contentView.bounds.origin.x == Catch::Approx(50.0).margin(0.5));

        // 4. Switching active tab back to Default auto-scrolls origin.x back to 0.
        storage->SetActiveCollection(default_id);
        REQUIRE(pump_until([&] { return CppIvarRef<std::string>(overlay, "m_ActiveId") == default_id; }));
        [window.contentView layoutSubtreeIfNeeded];
        CHECK(tab_scroll.contentView.bounds.origin.x == Catch::Approx(0.0).margin(0.5));

        // 5. Adding a missing item to off-screen tab 11 reveals the overflow red dot.
        const std::vector<CollectedItemInput> missing_items = {
            CollectedItemInput{.path = (tmp.directory / "missing_tab11.txt").string(),
                               .is_dir = false,
                               .size = 0,
                               .status = CollectedItemStatus::Missing}};
        storage->AddItems(tab_11_id, missing_items);
        REQUIRE(pump_until([&] { return overflow_dot.hidden == false; }));

        // 6. Quick Filter hides overflow button; clearing restores it.
        reinterpret_cast<void (*)(id, SEL)>(objc_msgSend)(overlay, NSSelectorFromString(@"activateQuickFilterInput"));
        CHECK(overflow_btn.hidden == true);
        reinterpret_cast<void (*)(id, SEL, bool)>(objc_msgSend)(
            overlay, NSSelectorFromString(@"clearQuickFilterRestoreFocus:"), false);
        CHECK(overflow_btn.hidden == false);

        // 7. Overflow menu lists all 11 tabs (active checked) + separator + New Collection.
        NSMenu *const menu = reinterpret_cast<NSMenu *(*)(id, SEL)>(objc_msgSend)(
            overlay, NSSelectorFromString(@"buildAllCollectionsMenu"));
        REQUIRE(menu != nil);
        REQUIRE(menu.itemArray.count == 13);
        int checked_count = 0;
        for( NSUInteger i = 0; i < 11; ++i ) {
            NSMenuItem *const item = menu.itemArray[i];
            if( item.state == NSControlStateValueOn ) {
                ++checked_count;
                CHECK(default_id == [item.representedObject UTF8String]);
            }
        }
        CHECK(checked_count == 1);
        CHECK(menu.itemArray[11].isSeparatorItem == true);
        CHECK(menu.itemArray[12].action == NSSelectorFromString(@"onCreateCollection:"));
        CHECK([menu.itemArray[10].title rangeOfString:@"1"].location != NSNotFound);

        // 8. Teardown releases overlay cleanly.
        [overlay teardownOverlay];
        [window close];
    }
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, false);
    CHECK(weak_overlay == nil);
}

TEST_CASE(PREFIX
          "FileCollectorOverlay context menu puts Open first, validates missing items, and guards empty double-click")
{
    const TempTestDir tmp;
    const auto f_valid = TouchFile(tmp.directory / "doc.txt", "hello");
    const auto d_folder = tmp.directory / "NormalFolder";
    std::filesystem::create_directories(d_folder);
    const auto f_missing = tmp.directory / "missing.txt";

    auto storage = std::make_shared<FileCollectorStorage>(tmp.directory / "open_menu_test.json", "Default", false);
    const std::vector<CollectedItemInput> seed_items = {
        {.path = f_valid.string(), .is_dir = false, .size = 5, .status = CollectedItemStatus::Valid},
        {.path = d_folder.string(), .is_dir = true, .size = 0, .status = CollectedItemStatus::Valid},
        {.path = f_missing.string(), .is_dir = false, .size = 0, .status = CollectedItemStatus::Missing},
    };
    storage->AddItems(storage->ActiveCollectionId(), seed_items);

    CollectorSplitViewFixture fixture;
    @autoreleasepool {
        NSWindow *const window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 500, 320)
                                                             styleMask:NSWindowStyleMaskTitled
                                                               backing:NSBackingStoreBuffered
                                                                 defer:NO];
        window.releasedWhenClosed = NO;

        FileCollectorOverlay *const overlay = [[FileCollectorOverlay alloc] initWithFrame:NSMakeRect(0, 0, 500, 320)
                                                                                  storage:storage
                                                                               nativeHost:*NativeEnv().host
                                                                            themesManager:fixture.themes
                                                                                   config:fixture.config];
        [window.contentView addSubview:overlay];
        [overlay reloadAll];

        NSTableView *const table = [overlay valueForKey:@"m_TableView"];
        NSView *const notice_bar = [overlay valueForKey:@"m_NoticeBar"];
        NSTextField *const notice_label = [overlay valueForKey:@"m_NoticeLabel"];
        REQUIRE(table != nil);
        REQUIRE(notice_bar != nil);
        REQUIRE(notice_label != nil);
        REQUIRE(table.menu != nil);
        REQUIRE(table.menu.itemArray.count >= 2);

        // 1. Primary context menu item is Open, followed by Reveal in Opposite Panel.
        CHECK(table.menu.itemArray[0].action == NSSelectorFromString(@"onContextOpen:"));
        CHECK(table.menu.itemArray[1].action == NSSelectorFromString(@"onContextReveal:"));

        // 2. Menu validation disables Open on Missing items while keeping Reveal enabled.
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:2] byExtendingSelection:false];
        CHECK_FALSE([overlay validateMenuItem:table.menu.itemArray[0]]);
        CHECK([overlay validateMenuItem:table.menu.itemArray[1]]);

        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:false];
        CHECK([overlay validateMenuItem:table.menu.itemArray[0]]);
        CHECK([overlay validateMenuItem:table.menu.itemArray[1]]);

        // 3. Double-clicking empty space below rows (clickedRow == -1 with sender == table) does not trigger Open.
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:2] byExtendingSelection:false];
        CHECK(notice_bar.hidden);
        reinterpret_cast<void (*)(id, SEL, id)>(objc_msgSend)(
            overlay, NSSelectorFromString(@"onRowDoubleClick:"), table);
        CHECK(notice_bar.hidden);

        // 4. Plain Return routes to Open (not Reveal), showing a missing-item notice on the missing row.
        REQUIRE([window makeFirstResponder:table]);
        NSEvent *const ret_ev = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                                 location:NSZeroPoint
                                            modifierFlags:0
                                                timestamp:0
                                             windowNumber:window.windowNumber
                                                  context:nil
                                               characters:@"\r"
                              charactersIgnoringModifiers:@"\r"
                                                isARepeat:NO
                                                  keyCode:36];
        [table keyDown:ret_ev];
        CHECK_FALSE(notice_bar.hidden);
        CHECK(notice_label.stringValue.length > 0);

        [overlay teardownOverlay];
        [window close];
    }
}

TEST_CASE(PREFIX "FileCollectorOverlay Spacebar toggles floating preview, tracks selection/folders/missing, and "
                 "closes on detach")
{
    const TempTestDir tmp;
    const auto f_note = TouchFile(tmp.directory / "note.txt", "hello collector");
    const auto d_folder = tmp.directory / "FolderA";
    TouchFile(d_folder / "inside.txt", "child");
    const auto f_missing = tmp.directory / "missing.txt";
    const auto f_unmounted = tmp.directory / "unmounted.txt";

    auto storage = std::make_shared<FileCollectorStorage>(tmp.directory / "preview_test.json", "Default", false);
    const std::vector<CollectedItemInput> seed_items = {
        {.path = f_note.string(), .is_dir = false, .size = 15, .status = CollectedItemStatus::Valid},
        {.path = d_folder.string(), .is_dir = true, .size = 0, .status = CollectedItemStatus::Valid},
        {.path = f_missing.string(), .is_dir = false, .size = 0, .status = CollectedItemStatus::Missing},
        {.path = f_unmounted.string(), .is_dir = false, .size = 0, .status = CollectedItemStatus::Unmounted},
    };
    storage->AddItems(storage->ActiveCollectionId(), seed_items);

    nc::utility::TemporaryFileStorageImpl temp_storage(tmp.directory.native(), "collector_ql_ut");
    nc::panel::QuickLookVFSBridge ql_bridge(temp_storage);
    CollectorSplitViewFixture fixture;

    auto make_key = [](NSWindow *win, NSString *chars, unsigned short code, NSEventModifierFlags mods) {
        return [NSEvent keyEventWithType:NSEventTypeKeyDown
                                location:NSZeroPoint
                           modifierFlags:mods
                               timestamp:0
                            windowNumber:win.windowNumber
                                 context:nil
                              characters:chars
             charactersIgnoringModifiers:chars
                               isARepeat:NO
                                 keyCode:code];
    };

    @autoreleasepool {
        NSWindow *const window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 560, 360)
                                                             styleMask:NSWindowStyleMaskTitled
                                                               backing:NSBackingStoreBuffered
                                                                 defer:NO];
        window.releasedWhenClosed = NO;

        NCPanelQLPanelAdaptor *const adaptor = [[NCPanelQLPanelAdaptor alloc] initWithBridge:ql_bridge
                                                                                      config:fixture.config];
        FileCollectorOverlay *const overlay = [[FileCollectorOverlay alloc] initWithFrame:NSMakeRect(0, 0, 560, 360)
                                                                                  storage:storage
                                                                               nativeHost:*NativeEnv().host
                                                                            themesManager:fixture.themes
                                                                                   config:fixture.config];
        overlay.previewAdaptor = adaptor;
        [window.contentView addSubview:overlay];
        [overlay reloadAll];

        NSTableView *const table = [overlay valueForKey:@"m_TableView"];
        NSView *const notice_bar = [overlay valueForKey:@"m_NoticeBar"];
        REQUIRE(table != nil);
        REQUIRE(table.numberOfRows == 4);
        REQUIRE([window makeFirstResponder:table]);

        // 1. Space on a missing item while preview is closed does not open the preview and shows notice.
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:2] byExtendingSelection:false];
        [table keyDown:make_key(window, @" ", 49, 0)];
        CHECK_FALSE(adaptor.isVisible);
        CHECK_FALSE(notice_bar.hidden);

        // 2. Space on a valid file opens floating preview owned by overlay.
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:false];
        [table keyDown:make_key(window, @" ", 49, 0)];
        REQUIRE(adaptor.isVisible);
        CHECK(adaptor.owner == overlay);

        NSPanel *const floating_panel = [adaptor valueForKey:@"m_Panel"];
        NCPanelQLOverlay *const ql_overlay = [adaptor valueForKey:@"m_Overlay"];
        REQUIRE(floating_panel != nil);
        REQUIRE(ql_overlay != nil);
        CHECK([floating_panel.title isEqualToString:@"note.txt"]);

        // 3. Moving selection to a folder updates the floating preview to FolderBriefInfoView.
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:1] byExtendingSelection:false];
        CHECK([floating_panel.title isEqualToString:@"FolderA"]);
        {
            const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{2};
            while( std::chrono::steady_clock::now() < deadline ) {
                NSView *const fv = [ql_overlay valueForKey:@"m_FolderView"];
                if( fv != nil && !fv.hidden )
                    break;
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.005, false);
            }
        }
        NSView *const folder_view = [ql_overlay valueForKey:@"m_FolderView"];
        REQUIRE(folder_view != nil);
        CHECK_FALSE(folder_view.hidden);

        // 4. Moving selection to Missing / Unmounted updates the open preview to show a status message.
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:2] byExtendingSelection:false];
        CHECK([floating_panel.title isEqualToString:@"missing.txt"]);
        NSTextField *const status_label = [ql_overlay valueForKey:@"m_StatusLabel"];
        REQUIRE(status_label != nil);
        CHECK_FALSE(status_label.hidden);
        CHECK(folder_view.hidden);

        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:3] byExtendingSelection:false];
        CHECK([floating_panel.title isEqualToString:@"unmounted.txt"]);
        CHECK_FALSE(status_label.hidden);

        // 5. Esc dismisses an active quick filter first without closing the floating preview; second Esc closes it.
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:false];
        [table keyDown:make_key(window, @"n", 45, 0)];
        [table keyDown:make_key(window, @"o", 31, 0)];
        [table keyDown:make_key(window, @"t", 17, 0)];
        [table keyDown:make_key(window, @"e", 14, 0)];
        CHECK(table.numberOfRows == 1);
        [table keyDown:make_key(window, @"\x1b", 53, 0)];
        CHECK(table.numberOfRows == 4);
        CHECK(adaptor.isVisible);

        [table keyDown:make_key(window, @"\x1b", 53, 0)];
        CHECK_FALSE(adaptor.isVisible);
        CHECK(window.firstResponder == table);

        // 6. Custom Command-based panel.show_preview override works via performKeyEquivalent: on the table,
        //    and Space in explicit quick-filter field does not hijack preview toggling.
        {
            nc::config::Value overrides{nc::config::kObjectType};
            overrides.AddMember("panel.show_preview", nc::config::Value("⌘y"));
            fixture.config.Set("hotkeyOverrides_v1", overrides);
        }
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:false];
        CHECK([overlay performKeyEquivalent:make_key(window, @"y", 16, NSEventModifierFlagCommand)]);
        CHECK(adaptor.isVisible);
        CHECK([overlay performKeyEquivalent:make_key(window, @"y", 16, NSEventModifierFlagCommand)]);
        CHECK_FALSE(adaptor.isVisible);

        // Reset to default Space and verify quick-filter text field focus does not trigger preview.
        {
            nc::config::Value overrides{nc::config::kObjectType};
            fixture.config.Set("hotkeyOverrides_v1", overrides);
        }
        reinterpret_cast<void (*)(id, SEL)>(objc_msgSend)(overlay, NSSelectorFromString(@"activateQuickFilterInput"));
        CHECK_FALSE([overlay performKeyEquivalent:make_key(window, @" ", 49, 0)]);
        CHECK_FALSE(adaptor.isVisible);
        reinterpret_cast<void (*)(id, SEL, bool)>(objc_msgSend)(
            overlay, NSSelectorFromString(@"clearQuickFilterRestoreFocus:"), true);

        // 7. Detaching the collector closes an owned preview, but leaves previews owned by others untouched.
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:false];
        [table keyDown:make_key(window, @" ", 49, 0)];
        REQUIRE(adaptor.isVisible);
        [overlay overlayDidDetach];
        CHECK_FALSE(adaptor.isVisible);

        NSObject *const other_owner = [[NSObject alloc] init];
        [adaptor showForOwner:other_owner parentWindow:window];
        REQUIRE(adaptor.isVisible);
        [overlay overlayDidDetach];
        CHECK(adaptor.isVisible);
        CHECK(adaptor.owner == other_owner);
        [overlay teardownOverlay];
        CHECK(adaptor.isVisible);

        [adaptor close];
        [window close];
    }
}

@interface NCCollectorMockOwnerPanel : NSObject
@property(nonatomic) std::shared_ptr<DirectoryChangeRequest> lastRequest;
@property(nonatomic) int loadingTaskCount;
@property(nonatomic) uint64_t navigationEpoch;
@property(nonatomic) bool deferTaskExecution;
@property(nonatomic) std::function<void(const std::function<bool()> &)> capturedTask;
- (id)state;
- (std::expected<void, nc::Error>)GoToDirWithContext:(std::shared_ptr<DirectoryChangeRequest>)_request;
- (void)commitCancelableLoadingTask:(std::function<void(const std::function<bool()> &_is_cancelled)>)_task;
@end

@implementation NCCollectorMockOwnerPanel
@synthesize lastRequest;
@synthesize loadingTaskCount;
@synthesize navigationEpoch;
@synthesize deferTaskExecution;
@synthesize capturedTask;

- (id)state
{
    return nil;
}

- (std::expected<void, nc::Error>)GoToDirWithContext:(std::shared_ptr<DirectoryChangeRequest>)_request
{
    ++self.navigationEpoch;
    self.lastRequest = std::move(_request);
    return {};
}

- (void)commitCancelableLoadingTask:(std::function<void(const std::function<bool()> &_is_cancelled)>)_task
{
    ++self.loadingTaskCount;
    if( self.deferTaskExecution ) {
        self.capturedTask = std::move(_task);
        return;
    }
    if( _task )
        _task([] { return false; });
}

@end

TEST_CASE(PREFIX "FileCollectorOverlay opens archives as VFS and folders in opposite panel, while Shift+Return reveals")
{
    const TempTestDir tmp;
    const auto folder_path = tmp.directory / "SubFolder";
    std::filesystem::create_directories(folder_path);

    // Minimal valid 22-byte empty ZIP (End of Central Directory record).
    const auto zip_path = tmp.directory / "sample.ZIP";
    {
        static constexpr unsigned char kEmptyZip[22] = {0x50, 0x4b, 0x05, 0x06};
        std::ofstream ofs(zip_path, std::ios::binary);
        ofs.write(reinterpret_cast<const char *>(kEmptyZip), sizeof(kEmptyZip));
    }

    auto storage = std::make_shared<FileCollectorStorage>(tmp.directory / "archive_open_test.json", "Default", false);
    const std::vector<CollectedItemInput> seed_items = {
        {.path = zip_path.string(), .is_dir = false, .size = 22, .status = CollectedItemStatus::Valid},
        {.path = folder_path.string(), .is_dir = true, .size = 0, .status = CollectedItemStatus::Valid},
    };
    storage->AddItems(storage->ActiveCollectionId(), seed_items);

    CollectorSplitViewFixture fixture;
    auto make_key = [](NSWindow *win, NSString *chars, unsigned short code, NSEventModifierFlags mods) {
        return [NSEvent keyEventWithType:NSEventTypeKeyDown
                                location:NSZeroPoint
                           modifierFlags:mods
                               timestamp:0
                            windowNumber:win.windowNumber
                                 context:nil
                              characters:chars
             charactersIgnoringModifiers:chars
                               isARepeat:NO
                                 keyCode:code];
    };

    @autoreleasepool {
        NSWindow *const window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 500, 320)
                                                             styleMask:NSWindowStyleMaskTitled
                                                               backing:NSBackingStoreBuffered
                                                                 defer:NO];
        window.releasedWhenClosed = NO;

        FileCollectorOverlay *const overlay = [[FileCollectorOverlay alloc] initWithFrame:NSMakeRect(0, 0, 500, 320)
                                                                                  storage:storage
                                                                               nativeHost:*NativeEnv().host
                                                                            themesManager:fixture.themes
                                                                                   config:fixture.config];
        NCCollectorMockOwnerPanel *const mock_owner = [[NCCollectorMockOwnerPanel alloc] init];
        [overlay overlayDidAttachToOwner:reinterpret_cast<PanelController *>(mock_owner)
                                  onSide:NCPanelOverlaySideRight];
        [window.contentView addSubview:overlay];
        [overlay reloadAll];

        NSTableView *const table = [overlay valueForKey:@"m_TableView"];
        REQUIRE(table != nil);
        REQUIRE(table.numberOfRows == 2);
        REQUIRE([window makeFirstResponder:table]);

        // 1. Plain Return on a .ZIP archive mounts it as a VFS in the opposite panel (does not launch system app).
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:false];
        [table keyDown:make_key(window, @"\r", 36, 0)];
        CHECK(mock_owner.loadingTaskCount == 1);
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{2};
        while( mock_owner.lastRequest == nullptr && std::chrono::steady_clock::now() < deadline )
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.005, false);
        REQUIRE(mock_owner.lastRequest != nullptr);
        CHECK(mock_owner.lastRequest->RequestedDirectory == "/");
        REQUIRE(mock_owner.lastRequest->VFS != nullptr);
        CHECK_FALSE(mock_owner.lastRequest->VFS->IsNativeFS());

        // 2. Plain Return on a regular folder enters that folder in the opposite panel.
        mock_owner.lastRequest = nullptr;
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:1] byExtendingSelection:false];
        [table keyDown:make_key(window, @"\r", 36, 0)];
        REQUIRE(mock_owner.lastRequest != nullptr);
        CHECK(mock_owner.lastRequest->RequestedDirectory == folder_path.string());
        REQUIRE(mock_owner.lastRequest->VFS != nullptr);
        CHECK(mock_owner.lastRequest->VFS->IsNativeFS());

        // 3. Shift+Return on the archive reveals it in its parent directory in the opposite panel.
        mock_owner.lastRequest = nullptr;
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:false];
        [table keyDown:make_key(window, @"\r", 36, NSEventModifierFlagShift)];
        REQUIRE(mock_owner.lastRequest != nullptr);
        CHECK(mock_owner.lastRequest->RequestedDirectory == tmp.directory.string());
        CHECK(mock_owner.lastRequest->RequestFocusedEntry == "sample.ZIP");
        CHECK(mock_owner.loadingTaskCount == 1);

        [overlay teardownOverlay];
        [window close];
    }
}

TEST_CASE(PREFIX "FileCollectorOverlay uses live stat for single-item open, guards navigationEpoch, and notifies on "
                 "unreadable archives")
{
    const TempTestDir tmp;
    const auto real_dir = tmp.directory / "RealDir";
    const auto unknown_dir = tmp.directory / "UnknownDropDir";
    std::filesystem::create_directories(real_dir);
    std::filesystem::create_directories(unknown_dir);

    const auto dir_symlink = tmp.directory / "LinkToDir";
    std::filesystem::create_directory_symlink(real_dir, dir_symlink);

    const auto broken_symlink = tmp.directory / "BrokenLink";
    std::filesystem::create_symlink(tmp.directory / "DoesNotExist", broken_symlink);

    const auto valid_zip = tmp.directory / "valid.zip";
    {
        static constexpr unsigned char kEmptyZip[22] = {0x50, 0x4b, 0x05, 0x06};
        std::ofstream ofs(valid_zip, std::ios::binary);
        ofs.write(reinterpret_cast<const char *>(kEmptyZip), sizeof(kEmptyZip));
    }

    const auto corrupt_zip = tmp.directory / "corrupt.zip";
    {
        std::ofstream ofs(corrupt_zip, std::ios::binary);
        ofs << "definitely not a valid zip archive";
    }

    auto storage = std::make_shared<FileCollectorStorage>(tmp.directory / "live_stat_open_test.json", "Default", false);
    const std::vector<CollectedItemInput> seed_items = {
        // Row 0: symlink to directory with is_dir=false (as recorded by lstat watcher).
        {.path = dir_symlink.string(), .is_dir = false, .size = 0, .status = CollectedItemStatus::Valid},
        // Row 1: freshly dropped Unknown directory with is_dir=false.
        {.path = unknown_dir.string(), .is_dir = false, .size = 0, .status = CollectedItemStatus::Unknown},
        // Row 2: broken symlink cached as Valid before watcher update.
        {.path = broken_symlink.string(), .is_dir = false, .size = 0, .status = CollectedItemStatus::Valid},
        // Row 3: valid ZIP for navigationEpoch / cancellation checks.
        {.path = valid_zip.string(), .is_dir = false, .size = 22, .status = CollectedItemStatus::Valid},
        // Row 4: corrupt ZIP that fails OpenFileAsArchive.
        {.path = corrupt_zip.string(), .is_dir = false, .size = 34, .status = CollectedItemStatus::Valid},
    };
    storage->AddItems(storage->ActiveCollectionId(), seed_items);

    CollectorSplitViewFixture fixture;
    auto make_key = [](NSWindow *win, NSString *chars, unsigned short code, NSEventModifierFlags mods) {
        return [NSEvent keyEventWithType:NSEventTypeKeyDown
                                location:NSZeroPoint
                           modifierFlags:mods
                               timestamp:0
                            windowNumber:win.windowNumber
                                 context:nil
                              characters:chars
             charactersIgnoringModifiers:chars
                               isARepeat:NO
                                 keyCode:code];
    };
    auto drain_main_queue = [] {
        __block bool flushed = false;
        dispatch_async(dispatch_get_main_queue(), ^{
          flushed = true;
        });
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{2};
        while( !flushed && std::chrono::steady_clock::now() < deadline )
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.005, false);
    };

    nc::utility::TemporaryFileStorageImpl temp_storage(tmp.directory.native(), "ql_open_test");
    nc::panel::QuickLookVFSBridge bridge(temp_storage);

    @autoreleasepool {
        NSWindow *const window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 500, 320)
                                                             styleMask:NSWindowStyleMaskTitled
                                                               backing:NSBackingStoreBuffered
                                                                 defer:NO];
        window.releasedWhenClosed = NO;

        NCPanelQLPanelAdaptor *const adaptor = [[NCPanelQLPanelAdaptor alloc] initWithBridge:bridge
                                                                                      config:fixture.config];

        FileCollectorOverlay *const overlay = [[FileCollectorOverlay alloc] initWithFrame:NSMakeRect(0, 0, 500, 320)
                                                                                  storage:storage
                                                                               nativeHost:*NativeEnv().host
                                                                            themesManager:fixture.themes
                                                                                   config:fixture.config];
        overlay.previewAdaptor = adaptor;
        NCCollectorMockOwnerPanel *const mock_owner = [[NCCollectorMockOwnerPanel alloc] init];
        [overlay overlayDidAttachToOwner:reinterpret_cast<PanelController *>(mock_owner)
                                  onSide:NCPanelOverlaySideRight];
        [window.contentView addSubview:overlay];
        [overlay reloadAll];

        NSTableView *const table = [overlay valueForKey:@"m_TableView"];
        NSView *const notice_bar = [overlay valueForKey:@"m_NoticeBar"];
        NSTextField *const notice_label = [overlay valueForKey:@"m_NoticeLabel"];
        REQUIRE(table != nil);
        REQUIRE(notice_bar != nil);
        REQUIRE(notice_label != nil);
        REQUIRE(table.numberOfRows == 5);
        REQUIRE([window makeFirstResponder:table]);

        // 1. Symlink to directory (even with cached is_dir=false) opens in opposite panel and closes owned preview.
        [adaptor showForOwner:overlay parentWindow:window];
        REQUIRE(adaptor.isVisible);
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:false];
        [table keyDown:make_key(window, @"\r", 36, 0)];
        REQUIRE(mock_owner.lastRequest != nullptr);
        CHECK(mock_owner.lastRequest->RequestedDirectory == dir_symlink.string());
        REQUIRE(mock_owner.lastRequest->VFS != nullptr);
        CHECK(mock_owner.lastRequest->VFS->IsNativeFS());
        CHECK(mock_owner.loadingTaskCount == 0);
        CHECK_FALSE(adaptor.isVisible);

        // 2. Freshly dropped Unknown directory with is_dir=false opens in opposite panel via live stat().
        mock_owner.lastRequest = nullptr;
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:1] byExtendingSelection:false];
        [table keyDown:make_key(window, @"\r", 36, 0)];
        REQUIRE(mock_owner.lastRequest != nullptr);
        CHECK(mock_owner.lastRequest->RequestedDirectory == unknown_dir.string());
        REQUIRE(mock_owner.lastRequest->VFS != nullptr);
        CHECK(mock_owner.lastRequest->VFS->IsNativeFS());

        // 3. Broken symlink shows missing notice instead of attempting to open.
        mock_owner.lastRequest = nullptr;
        notice_bar.hidden = true;
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:2] byExtendingSelection:false];
        [table keyDown:make_key(window, @"\r", 36, 0)];
        CHECK(mock_owner.lastRequest == nullptr);
        CHECK_FALSE(notice_bar.hidden);

        // 4. Stale navigationEpoch prevents delayed archive open from clobbering newer navigation.
        mock_owner.lastRequest = nullptr;
        mock_owner.deferTaskExecution = true;
        mock_owner.navigationEpoch = 100;
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:3] byExtendingSelection:false];
        [table keyDown:make_key(window, @"\r", 36, 0)];
        REQUIRE(mock_owner.capturedTask != nullptr);
        mock_owner.capturedTask([] { return false; });
        mock_owner.navigationEpoch = 101;
        drain_main_queue();
        CHECK(mock_owner.lastRequest == nullptr);

        // 4b. Cancelled archive task neither navigates nor shows an error notice.
        notice_bar.hidden = true;
        mock_owner.capturedTask = nullptr;
        [table keyDown:make_key(window, @"\r", 36, 0)];
        REQUIRE(mock_owner.capturedTask != nullptr);
        mock_owner.capturedTask([] { return true; });
        drain_main_queue();
        CHECK(mock_owner.lastRequest == nullptr);
        CHECK(notice_bar.hidden);

        // 5. Corrupt/unreadable .zip displays the notice bar instead of failing silently.
        mock_owner.deferTaskExecution = false;
        mock_owner.lastRequest = nullptr;
        notice_bar.hidden = true;
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:4] byExtendingSelection:false];
        [table keyDown:make_key(window, @"\r", 36, 0)];
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{2};
        while( notice_bar.hidden && std::chrono::steady_clock::now() < deadline )
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.005, false);
        CHECK_FALSE(notice_bar.hidden);
        CHECK(notice_label.stringValue.length > 0);
        CHECK(mock_owner.lastRequest == nullptr);

        [adaptor close];
        [overlay teardownOverlay];
        [window close];
    }
}

TEST_CASE(PREFIX "FileCollectorStorage rejects embedded NUL in NormalizePath, AddItems, and JSON load")
{
    const std::string with_nul = std::string{"/tmp/hello"} + '\0' + "world.txt";
    CHECK(FileCollectorStorage::NormalizePath(with_nul).empty());

    const TempTestDir tmp;
    {
        FileCollectorStorage storage(tmp.directory / "nul_add.json", "Default", false);
        const std::vector<CollectedItemInput> inputs{
            CollectedItemInput{.path = with_nul, .is_dir = false, .size = 0, .status = CollectedItemStatus::Unknown},
        };
        const auto res = storage.AddItems(storage.ActiveCollectionId(), inputs);
        CHECK(res.added_count == 0);
        CHECK(res.rejected_count == 1);
        CHECK(storage.TotalItemsCount() == 0);
    }

    const auto nul_json_path = tmp.directory / "nul_load.json";
    const std::string raw =
        R"({"version":1,"active_id":"t1","collections":[{"id":"t1","title":"Default","items":[{"path":"/tmp/a\u0000b"}]}]})";
    TouchFile(nul_json_path, raw);
    {
        FileCollectorStorage storage(nul_json_path, "Default", false);
        CHECK(storage.PersistenceIsBlocked());
        CHECK_FALSE(storage.HasPersistenceFailure());
        CHECK(storage.TotalItemsCount() == 0);
        CHECK(storage.FlushPersistence()); // unmutated blocked storage does not fail quit flush
        const std::vector<CollectedItemInput> valid_in{
            CollectedItemInput{
                .path = "/tmp/other.txt", .is_dir = false, .size = 1, .status = CollectedItemStatus::Valid},
        };
        storage.AddItems(storage.ActiveCollectionId(), valid_in);
        CHECK_FALSE(storage.FlushPersistence()); // mutated while blocked warns on quit flush
    }
    std::ifstream ifs(nul_json_path, std::ios::binary);
    std::ostringstream oss;
    oss << ifs.rdbuf();
    CHECK(oss.str() == raw);
}

TEST_CASE(PREFIX "FileCollectorStorage fails closed on invalid/unreadable JSON and preserves original file bytes")
{
    const TempTestDir tmp;
    const auto real_file = TouchFile(tmp.directory / "sample.txt", "abc");

    auto read_all = [](const std::filesystem::path &_path) {
        std::ifstream ifs(_path, std::ios::binary);
        std::ostringstream oss;
        oss << ifs.rdbuf();
        return oss.str();
    };

    const std::vector<std::pair<std::string, std::string>> bad_payloads = {
        {"corrupt.json", "{not valid json"},
        {"empty.json", ""},
        {"root_array.json", "[]"},
        {"missing_version.json", R"({"active_id":"t1","collections":[{"id":"t1","title":"Default","items":[]}]})"},
        {"future_version.json",
         R"({"version":99,"active_id":"t1","collections":[{"id":"t1","title":"Default","items":[]}]})"},
        {"float_version.json",
         R"({"version":1.0,"active_id":"t1","collections":[{"id":"t1","title":"Default","items":[]}]})"},
        {"missing_collections.json", R"({"version":1,"active_id":"t1"})"},
        {"bad_item_path_type.json",
         R"({"version":1,"active_id":"t1","collections":[{"id":"t1","title":"Default","items":[{"path":17}]}]})"},
        {"negative_size.json",
         R"({"version":1,"active_id":"t1","collections":[{"id":"t1","title":"Default","items":[{"path":"/tmp/a","size":-1}]}]})"},
        {"float_size.json",
         R"({"version":1,"active_id":"t1","collections":[{"id":"t1","title":"Default","items":[{"path":"/tmp/a","size":1.5}]}]})"},
        {"bad_is_dir.json",
         R"({"version":1,"active_id":"t1","collections":[{"id":"t1","title":"Default","items":[{"path":"/tmp/a","is_dir":1}]}]})"},
        {"float_added_at.json",
         R"({"version":1,"active_id":"t1","collections":[{"id":"t1","title":"Default","items":[{"path":"/tmp/a","added_at":1.5}]}]})"},
        {"missing_active_id.json", R"({"version":1,"collections":[{"id":"t1","title":"Default","items":[]}]})"},
        {"unknown_active_id.json",
         R"({"version":1,"active_id":"other","collections":[{"id":"t1","title":"Default","items":[]}]})"},
        {"dup_tab_id.json",
         R"({"version":1,"active_id":"t1","collections":[{"id":"t1","title":"A","items":[]},{"id":"t1","title":"B","items":[]}]})"},
        {"empty_title.json", R"({"version":1,"active_id":"t1","collections":[{"id":"t1","title":"   ","items":[]}]})"},
    };

    for( const auto &[filename, payload] : bad_payloads ) {
        INFO("Case: " << filename);
        const auto path = TouchFile(tmp.directory / filename, payload);
        {
            FileCollectorStorage storage(path, "Default", false);
            CHECK(storage.PersistenceIsBlocked());
            CHECK_FALSE(storage.HasPersistenceFailure());
            CHECK(storage.CollectionSummaries().size() == 1);
            CHECK(storage.FlushPersistence());

            const std::vector<std::string> to_add{real_file.string()};
            const auto add_res = storage.AddItems(storage.ActiveCollectionId(), MakeProbedInputs(to_add));
            CHECK(add_res.added_count == 1);
            CHECK_FALSE(storage.FlushPersistence());
        }
        CHECK(read_all(path) == payload);
    }

    // Non-regular target (directory at storage path) also fails closed without touching it.
    const auto dir_target = tmp.directory / "dir_as_json";
    std::filesystem::create_directories(dir_target);
    {
        FileCollectorStorage storage(dir_target, "Default", false);
        CHECK(storage.PersistenceIsBlocked());
        CHECK(storage.FlushPersistence());
        storage.CreateCollection("Temp");
        CHECK_FALSE(storage.FlushPersistence());
    }
    CHECK(std::filesystem::is_directory(dir_target));

    // Unreadable file (chmod 000) fails closed and preserves contents when non-root.
    if( ::geteuid() != 0 ) {
        const auto unreadable =
            TouchFile(tmp.directory / "unreadable.json",
                      R"({"version":1,"active_id":"t1","collections":[{"id":"t1","title":"Default","items":[]}]})");
        struct ChmodRestore {
            std::filesystem::path p;
            ~ChmodRestore() { ::chmod(p.c_str(), 0600); }
        } restore{unreadable};
        REQUIRE(::chmod(unreadable.c_str(), 0000) == 0);
        {
            FileCollectorStorage storage(unreadable, "Default", false);
            CHECK(storage.PersistenceIsBlocked());
            storage.CreateCollection("BlockedEdit");
            CHECK_FALSE(storage.FlushPersistence());
        }
        REQUIRE(::chmod(unreadable.c_str(), 0600) == 0);
        CHECK(read_all(unreadable) ==
              R"({"version":1,"active_id":"t1","collections":[{"id":"t1","title":"Default","items":[]}]})");
    }
}

TEST_CASE(PREFIX "FileCollectorStorage loads and persists symlinked storage file cleanly")
{
    const TempTestDir tmp;
    const auto f1 = TouchFile(tmp.directory / "f1.txt", "1");
    const auto f2 = TouchFile(tmp.directory / "f2.txt", "22");
    const auto dotfiles_dir = tmp.directory / "dotfiles";
    const auto target_json = dotfiles_dir / "file_collector.json";
    const auto link_json = tmp.directory / "linked_collector.json";

    {
        FileCollectorStorage seed(target_json, "Default", false);
        const std::vector<std::string> p1{f1.string()};
        seed.AddItems(seed.ActiveCollectionId(), MakeProbedInputs(p1));
        CHECK(seed.FlushPersistence());
    }
    std::filesystem::create_symlink(target_json, link_json);

    {
        FileCollectorStorage via_link(link_json, "Default", false);
        CHECK_FALSE(via_link.PersistenceIsBlocked());
        CHECK_FALSE(via_link.HasPersistenceFailure());
        CHECK(via_link.TotalItemsCount() == 1);

        const std::vector<std::string> p2{f2.string()};
        via_link.AddItems(via_link.ActiveCollectionId(), MakeProbedInputs(p2));
        CHECK(via_link.FlushPersistence());
        CHECK_FALSE(via_link.HasPersistenceFailure());
    }

    CHECK(std::filesystem::is_symlink(link_json));

    FileCollectorStorage reloaded_link(link_json, "Default", false);
    CHECK_FALSE(reloaded_link.PersistenceIsBlocked());
    CHECK(reloaded_link.TotalItemsCount() == 2);

    FileCollectorStorage reloaded_target(target_json, "Default", false);
    CHECK_FALSE(reloaded_target.PersistenceIsBlocked());
    CHECK(reloaded_target.TotalItemsCount() == 2);
}

TEST_CASE(PREFIX "FileCollectorStorage fails closed on dangling and broken symlinks without overwriting symlink")
{
    const TempTestDir tmp;
    const auto f1 = TouchFile(tmp.directory / "a.txt", "1");
    const auto f2 = TouchFile(tmp.directory / "b.txt", "22");

    // (a) Loading a dangling symlink blocks persistence and leaves the symlink untouched.
    {
        const auto missing_target = tmp.directory / "never_existed.json";
        const auto dangling_link = tmp.directory / "dangling_collector.json";
        std::filesystem::create_symlink(missing_target, dangling_link);

        FileCollectorStorage storage(dangling_link, "Default", false);
        CHECK(storage.PersistenceIsBlocked());
        CHECK_FALSE(storage.HasPersistenceFailure());
        CHECK(storage.FlushPersistence());

        const std::vector<std::string> batch{f1.string()};
        storage.AddItems(storage.ActiveCollectionId(), MakeProbedInputs(batch));
        CHECK_FALSE(storage.FlushPersistence());

        CHECK(std::filesystem::is_symlink(dangling_link));
        CHECK_FALSE(std::filesystem::exists(missing_target));
    }

    // (b) Valid symlink loads cleanly, then target file is deleted -> write fails without overwriting symlink,
    // and recreating the target file allows FlushPersistence() to recover cleanly.
    {
        const auto dotfiles_dir = tmp.directory / "dotfiles_break";
        const auto target_json = dotfiles_dir / "file_collector.json";
        const auto link_json = tmp.directory / "live_link.json";

        {
            FileCollectorStorage seed(target_json, "Default", false);
            const std::vector<std::string> p1{f1.string()};
            seed.AddItems(seed.ActiveCollectionId(), MakeProbedInputs(p1));
            REQUIRE(seed.FlushPersistence());
        }
        std::filesystem::create_symlink(target_json, link_json);

        FileCollectorStorage via_link(link_json, "Default", false);
        REQUIRE_FALSE(via_link.PersistenceIsBlocked());
        REQUIRE(via_link.TotalItemsCount() == 1);

        // Delete target so the symlink becomes dangling after a clean load.
        std::filesystem::remove(target_json);
        REQUIRE(std::filesystem::is_symlink(link_json));

        const std::vector<std::string> p2{f2.string()};
        via_link.AddItems(via_link.ActiveCollectionId(), MakeProbedInputs(p2));
        CHECK(via_link.HasPersistenceFailure());
        CHECK_FALSE(via_link.FlushPersistence());
        CHECK(std::filesystem::is_symlink(link_json));
        CHECK_FALSE(std::filesystem::exists(target_json));

        // Recreate target file as a regular file -> FlushPersistence() recovers and updates target through symlink.
        TouchFile(target_json, "{}");
        CHECK(via_link.FlushPersistence());
        CHECK_FALSE(via_link.HasPersistenceFailure());
        CHECK(std::filesystem::is_symlink(link_json));

        FileCollectorStorage reloaded_target(target_json, "Default", false);
        CHECK_FALSE(reloaded_target.PersistenceIsBlocked());
        CHECK(reloaded_target.TotalItemsCount() == 2);

        FileCollectorStorage reloaded_link(link_json, "Default", false);
        CHECK_FALSE(reloaded_link.PersistenceIsBlocked());
        CHECK(reloaded_link.TotalItemsCount() == 2);
    }
    // (c) Valid symlink whose target becomes a directory fails closed without overwriting symlink.
    {
        const auto target_path = tmp.directory / "symlink_dir_target.json";
        const auto link_path = tmp.directory / "symlink_to_dir.json";
        {
            FileCollectorStorage seed(target_path, "Default", false);
            const std::vector<std::string> p1{f1.string()};
            seed.AddItems(seed.ActiveCollectionId(), MakeProbedInputs(p1));
            REQUIRE(seed.FlushPersistence());
        }
        std::filesystem::create_symlink(target_path, link_path);

        FileCollectorStorage via_link(link_path, "Default", false);
        REQUIRE_FALSE(via_link.PersistenceIsBlocked());

        std::filesystem::remove(target_path);
        std::filesystem::create_directories(target_path);

        const std::vector<std::string> p2{f2.string()};
        via_link.AddItems(via_link.ActiveCollectionId(), MakeProbedInputs(p2));
        CHECK(via_link.HasPersistenceFailure());
        CHECK_FALSE(via_link.FlushPersistence());
        CHECK(std::filesystem::is_symlink(link_path));
        CHECK(std::filesystem::is_directory(target_path));
    }
}

TEST_CASE(PREFIX "FileCollectorStorage sanitizes default/collection titles against whitespace and embedded NUL")
{
    const TempTestDir tmp;
    const std::string nul_title = std::string{"Bad"} + '\0' + "Title";

    // Constructor trims and rejects whitespace-only or NUL default titles, falling back to "Default".
    {
        const auto p_ws = tmp.directory / "ws_default.json";
        {
            FileCollectorStorage s(p_ws, "   \t\n ", false);
            REQUIRE(s.ActiveCollectionSnapshot() != nullptr);
            CHECK(s.ActiveCollectionSnapshot()->title == "Default");
            s.CreateCollection(nul_title);
            CHECK(s.ActiveCollectionSnapshot()->title == "Default");
            CHECK(s.FlushPersistence());
        }
        FileCollectorStorage reloaded(p_ws, "Default", false);
        CHECK_FALSE(reloaded.PersistenceIsBlocked());
        CHECK(reloaded.CollectionSummaries().size() == 2);
    }

    {
        const auto p_nul = tmp.directory / "nul_default.json";
        FileCollectorStorage s(p_nul, nul_title, false);
        REQUIRE(s.ActiveCollectionSnapshot() != nullptr);
        CHECK(s.ActiveCollectionSnapshot()->title == "Default");
        CHECK_FALSE(s.RenameCollection(s.ActiveCollectionId(), nul_title));
        CHECK_FALSE(s.RenameCollection(s.ActiveCollectionId(), "   "));
        CHECK(s.RenameCollection(s.ActiveCollectionId(), "  Clean  "));
        CHECK(s.ActiveCollectionSnapshot()->title == "Clean");
        CHECK(s.FlushPersistence());

        FileCollectorStorage reloaded(p_nul, "  Custom  ", false);
        CHECK_FALSE(reloaded.PersistenceIsBlocked());
        CHECK(reloaded.ActiveCollectionSnapshot()->title == "Clean");
    }
}

TEST_CASE(PREFIX "FileCollectorStorage destroys persistence status observers outside internal locks")
{
    const TempTestDir tmp;
    const auto json_path = tmp.directory / "observer_dtor.json";

    struct ReentrantDtor {
        ReentrantDtor(FileCollectorStorage *_storage,
                      FileCollectorStorage::PersistenceStatusTicket *_other_ticket,
                      std::atomic_bool *_ran) noexcept
            : storage(_storage), other_ticket(_other_ticket), ran(_ran)
        {
        }
        ReentrantDtor(const ReentrantDtor &) = delete;
        ReentrantDtor &operator=(const ReentrantDtor &) = delete;

        FileCollectorStorage *storage = nullptr;
        FileCollectorStorage::PersistenceStatusTicket *other_ticket = nullptr;
        std::atomic_bool *ran = nullptr;
        ~ReentrantDtor()
        {
            if( other_ticket )
                *other_ticket = {};
            if( storage )
                (void)storage->HasPersistenceFailure();
            if( ran )
                ran->store(true, std::memory_order_release);
        }
    };

    // Case 1: Resetting a ticket whose callback destructor resets another ticket must not deadlock.
    {
        FileCollectorStorage storage(json_path, "Default", false);
        std::atomic_bool dtor_ran{false};
        auto ticket_b = storage.ObservePersistenceStatus([](bool) {});
        auto guard = std::make_shared<ReentrantDtor>(&storage, &ticket_b, &dtor_ran);
        auto ticket_a = storage.ObservePersistenceStatus([guard](bool) {});
        guard.reset();
        CHECK_FALSE(dtor_ran.load(std::memory_order_acquire));
        ticket_a = {};
        CHECK(dtor_ran.load(std::memory_order_acquire));
        CHECK_FALSE(static_cast<bool>(ticket_b));
    }

    // Case 2: Destroying FileCollectorStorage with active observers whose destructor resets another ticket must not
    // deadlock.
    {
        std::atomic_bool dtor_ran{false};
        FileCollectorStorage::PersistenceStatusTicket ticket_a;
        FileCollectorStorage::PersistenceStatusTicket ticket_b;
        {
            FileCollectorStorage storage(json_path, "Default", false);
            ticket_b = storage.ObservePersistenceStatus([](bool) {});
            auto guard = std::make_shared<ReentrantDtor>(&storage, &ticket_b, &dtor_ran);
            ticket_a = storage.ObservePersistenceStatus([guard](bool) {});
            guard.reset();
        }
        CHECK(dtor_ran.load(std::memory_order_acquire));
        CHECK_FALSE(static_cast<bool>(ticket_b));
    }
}

TEST_CASE(PREFIX "FileCollectorStorage re-entrant FlushPersistence reports false when dirty on worker thread")
{
    const TempTestDir tmp;
    const auto f1 = TouchFile(tmp.directory / "reentrant1.txt", "1");
    const auto json_path = tmp.directory / "reentrant_flush.json";

    std::atomic_bool saw_recovery{false};
    std::atomic_bool reentrant_flush_result{true};

    FileCollectorStorage storage(json_path, "Default", false);
    const auto ticket = storage.ObservePersistenceStatus([&](bool _failed) {
        if( !_failed ) {
            // Mutate storage inside the recovery callback (marking dirty = true) while DrainPersistLoop is in-flight
            // on this thread, then re-enter FlushPersistence(). It must report false because the new mutation has not
            // hit disk yet.
            storage.CreateCollection("DirtyDuringCallback");
            reentrant_flush_result.store(storage.FlushPersistence(), std::memory_order_release);
            saw_recovery.store(true, std::memory_order_release);
        }
    });

    // Fail first write, then remove collision and recover.
    std::filesystem::create_directories(json_path);
    const std::vector<std::string> batch{f1.string()};
    storage.AddItems(storage.ActiveCollectionId(), MakeProbedInputs(batch));
    REQUIRE(storage.HasPersistenceFailure());

    std::filesystem::remove(json_path);
    CHECK(storage.FlushPersistence());
    CHECK(saw_recovery.load(std::memory_order_acquire));
    CHECK_FALSE(reentrant_flush_result.load(std::memory_order_acquire));
    CHECK_FALSE(storage.HasPersistenceFailure());
    (void)ticket;

    // DrainPersistLoop must have drained the mutation made during the callback on its next loop iteration.
    FileCollectorStorage reloaded(json_path, "Default", false);
    CHECK_FALSE(reloaded.PersistenceIsBlocked());
    CHECK(reloaded.CollectionSummaries().size() == 2);
}

TEST_CASE(PREFIX "FileCollectorStorage clean load with zero mutations does not rewrite file on flush or destruction")
{
    const TempTestDir tmp;
    const auto f1 = TouchFile(tmp.directory / "only.txt", "data");
    const auto json_path = tmp.directory / "untouched.json";

    {
        FileCollectorStorage seed(json_path, "Default", false);
        const std::vector<std::string> p1{f1.string()};
        seed.AddItems(seed.ActiveCollectionId(), MakeProbedInputs(p1));
        CHECK(seed.FlushPersistence());
    }

    // Backdate mtime so any rewrite would observably change mtime and inode.
    const struct timespec old_times[2] = {
        {.tv_sec = 1700000000, .tv_nsec = 0},
        {.tv_sec = 1700000000, .tv_nsec = 0},
    };
    REQUIRE(::utimensat(AT_FDCWD, json_path.c_str(), old_times, 0) == 0);

    struct stat before_st{};
    REQUIRE(::stat(json_path.c_str(), &before_st) == 0);

    for( const bool async_mode : {false, true} ) {
        FileCollectorStorage loaded(json_path, "Default", async_mode);
        CHECK_FALSE(loaded.PersistenceIsBlocked());
        CHECK_FALSE(loaded.HasPersistenceFailure());
        CHECK(loaded.TotalItemsCount() == 1);
        CHECK(loaded.FlushPersistence());
    }

    struct stat after_st{};
    REQUIRE(::stat(json_path.c_str(), &after_st) == 0);
    CHECK(after_st.st_ino == before_st.st_ino);
    CHECK(after_st.st_mtimespec.tv_sec == before_st.st_mtimespec.tv_sec);
    CHECK(after_st.st_mtimespec.tv_nsec == before_st.st_mtimespec.tv_nsec);
}

TEST_CASE(PREFIX "FileCollectorStorage tracks write failure transitions, notifies outside locks, and recovers on flush")
{
    const TempTestDir tmp;
    const auto f1 = TouchFile(tmp.directory / "item1.txt", "hello");

    for( const bool async_mode : {false, true} ) {
        INFO("async_mode = " << async_mode);
        const auto json_path = tmp.directory / (async_mode ? "fail_async.json" : "fail_sync.json");

        std::mutex events_lock;
        std::condition_variable events_cv;
        std::vector<bool> events;
        bool callback_reentered = false;

        FileCollectorStorage storage(json_path, "Default", async_mode);
        CHECK_FALSE(storage.PersistenceIsBlocked());
        CHECK_FALSE(storage.HasPersistenceFailure());

        // Collide storage path with a directory so atomic rename deterministically fails (even as root).
        std::filesystem::create_directories(json_path);

        const auto ticket = storage.ObservePersistenceStatus([&](bool _failed) {
            // Re-entering storage queries inside callback proves no internal lock is held.
            const bool observed_flag = storage.HasPersistenceFailure();
            const size_t observed_count = storage.TotalItemsCount();
            std::lock_guard lock{events_lock};
            callback_reentered = (observed_flag == _failed) && (observed_count >= 1);
            events.push_back(_failed);
            events_cv.notify_all();
        });

        const std::vector<std::string> batch{f1.string()};
        storage.AddItems(storage.ActiveCollectionId(), MakeProbedInputs(batch));

        {
            std::unique_lock lock{events_lock};
            REQUIRE(events_cv.wait_for(lock, std::chrono::seconds{5}, [&] { return !events.empty(); }));
            CHECK(events == std::vector<bool>{true});
            CHECK(callback_reentered);
        }
        CHECK(storage.HasPersistenceFailure());
        CHECK_FALSE(storage.FlushPersistence());

        // Repeated failed flush must not fire duplicate failure notifications.
        {
            std::lock_guard lock{events_lock};
            CHECK(events == std::vector<bool>{true});
        }

        // Remove colliding directory so persistence can recover on FlushPersistence().
        std::filesystem::remove(json_path);
        CHECK(storage.FlushPersistence());
        CHECK_FALSE(storage.HasPersistenceFailure());

        {
            std::lock_guard lock{events_lock};
            CHECK(events == std::vector<bool>{true, false});
        }
        (void)ticket;

        FileCollectorStorage reloaded(json_path, "Default", false);
        CHECK_FALSE(reloaded.PersistenceIsBlocked());
        CHECK(reloaded.TotalItemsCount() == 1);
    }
}

TEST_CASE(PREFIX "FileCollectorOverlay displays persistence warning banner for blocked/failed storage and clears on "
                 "recovery without stale callback regression")
{
    const TempTestDir tmp;
    const auto f1 = TouchFile(tmp.directory / "doc.txt", "abc");

    auto drain_main_queue = [] {
        __block bool flushed = false;
        dispatch_async(dispatch_get_main_queue(), ^{
          flushed = true;
        });
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{2};
        while( !flushed && std::chrono::steady_clock::now() < deadline )
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.005, false);
    };

    CollectorSplitViewFixture fixture;

    // Part 1: Blocked on corrupt file shows banner immediately on init.
    const auto corrupt_path = TouchFile(tmp.directory / "overlay_corrupt.json", "{bad");
    auto blocked_storage = std::make_shared<FileCollectorStorage>(corrupt_path, "Default", false);
    REQUIRE(blocked_storage->PersistenceIsBlocked());
    @autoreleasepool {
        FileCollectorOverlay *const overlay = [[FileCollectorOverlay alloc] initWithFrame:NSMakeRect(0, 0, 500, 320)
                                                                                  storage:blocked_storage
                                                                               nativeHost:*NativeEnv().host
                                                                            themesManager:fixture.themes
                                                                                   config:fixture.config];
        NSView *const banner = [overlay valueForKey:@"m_PersistenceBanner"];
        NSTextField *const banner_label = [overlay valueForKey:@"m_PersistenceBannerLabel"];
        REQUIRE(banner != nil);
        REQUIRE(banner_label != nil);
        CHECK_FALSE(banner.hidden);
        CHECK(banner_label.stringValue.length > 0);
        [overlay teardownOverlay];
    }

    // Part 2: Write failure shows banner, recovery clears it, and stale queued failure callback cannot override
    // recovery.
    const auto fail_path = tmp.directory / "overlay_fail.json";
    auto live_storage = std::make_shared<FileCollectorStorage>(fail_path, "Default", false);
    @autoreleasepool {
        FileCollectorOverlay *const overlay = [[FileCollectorOverlay alloc] initWithFrame:NSMakeRect(0, 0, 500, 320)
                                                                                  storage:live_storage
                                                                               nativeHost:*NativeEnv().host
                                                                            themesManager:fixture.themes
                                                                                   config:fixture.config];
        NSView *const banner = [overlay valueForKey:@"m_PersistenceBanner"];
        NSTextField *const banner_label = [overlay valueForKey:@"m_PersistenceBannerLabel"];
        REQUIRE(banner != nil);
        REQUIRE(banner_label != nil);
        CHECK(banner.hidden);

        // Trigger write failure -> banner becomes visible once main-queue callback drains.
        std::filesystem::create_directories(fail_path);
        const std::vector<std::string> batch{f1.string()};
        live_storage->AddItems(live_storage->ActiveCollectionId(), MakeProbedInputs(batch));
        CHECK(live_storage->HasPersistenceFailure());
        drain_main_queue();
        CHECK_FALSE(banner.hidden);
        CHECK(banner_label.stringValue.length > 0);

        // Recover via FlushPersistence() -> banner clears.
        std::filesystem::remove(fail_path);
        CHECK(live_storage->FlushPersistence());
        CHECK_FALSE(live_storage->HasPersistenceFailure());
        drain_main_queue();
        CHECK(banner.hidden);

        // Stale failure callback race: fail (enqueues async main-queue block), immediately recover BEFORE main queue
        // runs -> draining main queue must keep banner hidden because it re-checks live HasPersistenceFailure().
        std::filesystem::remove(fail_path);
        std::filesystem::create_directories(fail_path);
        live_storage->CreateCollection("Second");
        CHECK(live_storage->HasPersistenceFailure());
        std::filesystem::remove(fail_path);
        CHECK(live_storage->FlushPersistence());
        CHECK_FALSE(live_storage->HasPersistenceFailure());
        drain_main_queue();
        CHECK(banner.hidden);

        [overlay teardownOverlay];
    }
}

TEST_CASE(PREFIX "FileCollectorStorage streaming yyjson parser handles multi-chunk files, escaping, key order, and "
                 "malformed inputs")
{
    const TempTestDir tmp;

    SECTION("Multi-chunk >4 MiB compact file with special escapes, CJK, duplicates, and roundtrip streaming save")
    {
        const auto json_path = tmp.directory / "multi_chunk.json";
        // Build >4.5 MiB JSON so items straddle the 2 MiB streaming read buffer multiple times.
        constexpr size_t kUniqueCount = 35'000;
        {
            std::ofstream ofs(json_path, std::ios::binary | std::ios::trunc);
            REQUIRE(ofs.is_open());
            // Put collections BEFORE version/active_id, and items BEFORE id/title, plus unknown nested fields.
            ofs << R"({"unknown_meta":{"nested":[1,2,"}\"escaped\\"],"flag":true},"collections":[{)"
                << R"("extra_col":[true,null,{"a":"b"}],"items":[)";
            for( size_t i = 0; i < kUniqueCount; ++i ) {
                if( i > 0 )
                    ofs << ',';
                ofs << R"({"added_at":)" << (int64_t{1700000000} + static_cast<int64_t>(i)) << R"(,"size":)"
                    << static_cast<uint64_t>(i * 1024ULL) << R"(,"is_dir":)" << ((i % 17 == 0) ? "true" : "false")
                    << R"(,"unknown_item":{"k":"v"},"path":"/Volumes/Data/测试目录_)" << (i % 100)
                    << R"(/file_\"quoted\"_\\slash\\_\t\n_)" << i << R"(.txt"})";
            }
            // Append duplicate entries across chunk boundary and duplicate key with different type ignored after first.
            ofs << R"(,{"path":"/Volumes/Data/测试目录_0/file_\"quoted\"_\\slash\\_\t\n_0.txt","is_dir":false,"size":1,"added_at":1})";
            ofs << R"(],"title":"  中文 \"Tab\" \\ 1  ","id":"tab-1"}],"active_id":"tab-1","version":1})";
        }
        REQUIRE(std::filesystem::file_size(json_path) > 4 * 1024 * 1024);

        FileCollectorStorage loaded(json_path, "Default", false);
        REQUIRE_FALSE(loaded.PersistenceIsBlocked());
        const auto snap = loaded.ActiveCollectionSnapshot();
        REQUIRE(snap != nullptr);
        CHECK(snap->id == "tab-1");
        CHECK(snap->title == "中文 \"Tab\" \\ 1");
        REQUIRE(snap->items.size() == kUniqueCount);
        CHECK(snap->items[0].path == "/Volumes/Data/测试目录_0/file_\"quoted\"_\\slash\\_\t\n_0.txt");
        CHECK(snap->items[0].is_dir == true);
        CHECK(snap->items[0].size == 0);
        CHECK(snap->items[kUniqueCount - 1].size == (kUniqueCount - 1) * 1024ULL);
        CHECK(snap->items[kUniqueCount - 1].added_at == static_cast<int64_t>(1700000000 + kUniqueCount - 1));

        // Mutate once to exercise the 256 KiB streaming compact writer, then reload and verify exact fidelity.
        const std::vector<CollectedItemInput> extra{
            CollectedItemInput{.path = "/tmp/extra_\"quote\"_\x01_end.txt", .is_dir = false, .size = 77},
        };
        const auto res = loaded.AddItems("tab-1", extra);
        CHECK(res.added_count == 1);
        REQUIRE(loaded.FlushPersistence());

        FileCollectorStorage reloaded(json_path, "Default", false);
        REQUIRE_FALSE(reloaded.PersistenceIsBlocked());
        const auto snap2 = reloaded.ActiveCollectionSnapshot();
        REQUIRE(snap2 != nullptr);
        REQUIRE(snap2->items.size() == kUniqueCount + 1);
        CHECK(snap2->items.back().path == "/tmp/extra_\"quote\"_\x01_end.txt");
        CHECK(snap2->items.back().size == 77);
        CHECK(snap2->items[0].path == snap->items[0].path);
        CHECK(snap2->items[kUniqueCount - 1].path == snap->items[kUniqueCount - 1].path);
    }

    SECTION("Strict RFC 8259 malformed inputs fail closed without overwriting file")
    {
        const std::vector<std::string> bad_payloads = {
            "",
            std::string{"\xEF\xBB\xBF"} +
                R"({"version":1,"active_id":"t1","collections":[{"id":"t1","title":"T","items":[]}]})",
            R"({"version":1,"active_id":"t1","collections":[{"id":"t1","title":"T","items":[]}]} trailing)",
            R"({"version":1,"active_id":"t1","collections":[{"id":"t1","title":"T","items":[],}]})",
            R"({"version":1.0,"active_id":"t1","collections":[{"id":"t1","title":"T","items":[]}]})",
            R"(/* comment */ {"version":1,"active_id":"t1","collections":[]})",
            R"({"version":1,"active_id":"t1","collections":[{"id":"t1","title":"T","items":[{"path":"/a","size":-1}]}]})",
            R"({"version":1,"active_id":"t1","collections":[{"id":"t1","title":"T","items":[{"path":"/a","added_at":18446744073709551615}]}]})",
            R"({"version":1,"active_id":"t1","collections":[{"id":"t1","title":"T","items":[{"path":"/a","is_dir":"yes"}]}]})",
            R"({"version":1,"active_id":"t1","collections":[{"id":"t1","title":"T","items":[{"path":"/a"}])",
            R"({"version":1,"active_id":"t1","collections":[{"id":"t1","title":"T","items":[{"path":"/a","extra":[1,2,}]}]}]})",
            R"({"version":1)",
            R"({"version":1,"collections":[],"trailing_num":1)",
            std::string{"{\"version\":1,\"active_id\":\"t1\",\"collections\":[{\"id\":\"t1\",\"title\":\"T\",\"items\":"
                        "[{\"path\":\"/tmp/bad_\xE9.txt\"}]}]}"},
        };
        for( size_t idx = 0; idx < bad_payloads.size(); ++idx ) {
            const auto p = tmp.directory / ("bad_" + std::to_string(idx) + ".json");
            {
                std::ofstream ofs(p, std::ios::binary | std::ios::trunc);
                ofs.write(bad_payloads[idx].data(), static_cast<std::streamsize>(bad_payloads[idx].size()));
            }
            FileCollectorStorage st(p, "Default", false);
            CHECK(st.PersistenceIsBlocked());
        }
    }

    SECTION("Invalid UTF-8 in memory refuses to overwrite valid on-disk file")
    {
        const auto json_path = tmp.directory / "utf8_guard.json";
        {
            FileCollectorStorage seed(json_path, "Default", false);
            const std::vector<CollectedItemInput> valid_item{
                CollectedItemInput{.path = "/tmp/valid_中文_😀.txt", .is_dir = false, .size = 42},
            };
            CHECK(seed.AddItems(seed.ActiveCollectionId(), valid_item).added_count == 1);
            REQUIRE(seed.FlushPersistence());
            CHECK_FALSE(seed.HasPersistenceFailure());
        }

        const std::vector<std::string> invalid_utf8_paths = {
            std::string{"/tmp/latin1_caf\xE9.txt"},
            std::string{"/tmp/overlong_\xC0\xAF.txt"},
            std::string{"/tmp/surrogate_\xED\xA0\x80.txt"},
            std::string{"/tmp/above_max_\xF4\x90\x80\x80.txt"},
            std::string{"/tmp/truncated_\xE6\xB5"},
            std::string{"/tmp/raw_\xFF.txt"},
        };

        for( const auto &bad_path : invalid_utf8_paths ) {
            FileCollectorStorage st(json_path, "Default", false);
            REQUIRE_FALSE(st.PersistenceIsBlocked());
            const std::vector<CollectedItemInput> bad_item{
                CollectedItemInput{.path = bad_path, .is_dir = false, .size = 1},
            };
            CHECK(st.AddItems(st.ActiveCollectionId(), bad_item).added_count == 1);
            CHECK(st.HasPersistenceFailure());
            CHECK_FALSE(st.FlushPersistence());

            // On-disk file must remain completely intact and strictly reloadable.
            FileCollectorStorage verify(json_path, "Default", false);
            REQUIRE_FALSE(verify.PersistenceIsBlocked());
            const auto snap = verify.ActiveCollectionSnapshot();
            REQUIRE(snap != nullptr);
            REQUIRE(snap->items.size() == 1);
            CHECK(snap->items[0].path == "/tmp/valid_中文_😀.txt");
            CHECK(snap->items[0].size == 42);
        }
    }
}

TEST_CASE(PREFIX "Shared archive whitelist covers tar shorthand extensions and reflects live config updates")
{
    nc::config::ConfigImpl cfg{g_ConfigJSON, std::make_shared<nc::config::NonPersistentOverwritesStorage>("")};

    CHECK(nc::panel::IsArchiveFilenameInWhitelist("bundle.zip", &cfg));
    CHECK(nc::panel::IsArchiveFilenameInWhitelist("BUNDLE.TGZ", &cfg));
    CHECK(nc::panel::IsArchiveFilenameInWhitelist("backup.tbz", &cfg));
    CHECK(nc::panel::IsArchiveFilenameInWhitelist("backup.tbz2", &cfg));
    CHECK(nc::panel::IsArchiveFilenameInWhitelist("backup.txz", &cfg));
    CHECK(nc::panel::IsArchiveFilenameInWhitelist("backup.tzst", &cfg));
    CHECK(nc::panel::IsArchiveFilenameInWhitelist("/dir/sub/.hidden.tgz", &cfg));
    CHECK_FALSE(nc::panel::IsArchiveFilenameInWhitelist(".zip", &cfg));
    CHECK_FALSE(nc::panel::IsArchiveFilenameInWhitelist("plain.txt", &cfg));
    CHECK_FALSE(nc::panel::IsArchiveFilenameInWhitelist("archive.zip.", &cfg));
    CHECK_FALSE(nc::panel::IsArchiveFilenameInWhitelist("custom.cbz", &cfg));

    // Mutating the whitelist takes effect immediately without restart.
    cfg.Set("filePanel.general.archivesExtensionsWhitelist", "zip, cbz");
    CHECK(nc::panel::IsArchiveFilenameInWhitelist("custom.cbz", &cfg));
    CHECK_FALSE(nc::panel::IsArchiveFilenameInWhitelist("backup.tgz", &cfg));
}
