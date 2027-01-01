// Copyright (C) 2019-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "UnitTests_main.h"
#include <Base/algo.h>
#include <Base/dispatch_cpp.h>
#include <NativeFSManagerImpl.h>
#include <algorithm>
#include <condition_variable>
#include <cstring>
#include <filesystem>
#include <mutex>
#include <sys/mount.h>
#include <sys/wait.h>
#include <thread>

#define PREFIX "nc::utility::NativeFSManager "

namespace nc::utility {
bool VolumePathsMatch(std::string_view _a, std::string_view _b) noexcept;
bool MatchesNetworkMountEntry(const NativeFileSystemInfo &_volume, const struct statfs &_entry) noexcept;

struct NativeFSManagerTestPeer {
    static void SetInfoFetcher(NativeFSManagerImpl &_fsm, std::function<bool(NativeFileSystemInfo &)> _fetcher);
    static void OnDidMount(NativeFSManagerImpl &_fsm, const std::string &_path);
    static void OnDidUnmount(NativeFSManagerImpl &_fsm, const std::string &_path);
    static void OnDidRename(NativeFSManagerImpl &_fsm, const std::string &_old_path, const std::string &_new_path);
    static bool WaitForAsyncMounts(NativeFSManagerImpl &_fsm, std::chrono::milliseconds _timeout);
    static void WaitForAsyncMountsUnconditionally(NativeFSManagerImpl &_fsm);
    static bool WaitForInitialEnrichments(NativeFSManagerImpl &_fsm, std::chrono::milliseconds _timeout);
    static size_t PendingMountCount(const NativeFSManagerImpl &_fsm);
};
} // namespace nc::utility

namespace {

using nc::utility::NativeFileSystemInfo;
using nc::utility::NativeFSManagerImpl;

static bool runMainLoopUntilExpectationOrTimeout(std::chrono::nanoseconds _timeout, std::function<bool()> _expectation);
static int Execute(const std::string &_command);

TEST_CASE(PREFIX "Fast lookup considers firmlinks")
{
    if( !std::filesystem::exists("/Applications/") )
        return; // on CI environment it's possible that this directory does not exist

    const NativeFSManagerImpl fsm;

    auto root_volume = fsm.VolumeFromPathFast("/");
    REQUIRE(root_volume != nullptr);
    CHECK(root_volume->mounted_at_path == "/");

    auto applications_volume = fsm.VolumeFromPathFast("/Applications/");
    REQUIRE(applications_volume != nullptr);
    CHECK(applications_volume != root_volume);
}

TEST_CASE(PREFIX "VolumeFromFD")
{
    const auto p1 = "/bin";
    const auto p2 = "/Users";

    const int fd1 = open(p1, O_RDONLY);
    REQUIRE(fd1 >= 0);
    const auto close_fd1 = at_scope_end([=] { close(fd1); });

    const int fd2 = open(p2, O_RDONLY);
    REQUIRE(fd2 >= 0);
    const auto close_fd2 = at_scope_end([=] { close(fd2); });

    NativeFSManagerImpl fsm;
    const auto info1_initial = fsm.VolumeFromFD(fd1);
    REQUIRE(info1_initial != nullptr);
    CHECK(info1_initial->mounted_at_path == "/");

    const auto info2_initial = fsm.VolumeFromFD(fd2);
    REQUIRE(info2_initial != nullptr);
    CHECK(info2_initial->mounted_at_path == "/System/Volumes/Data"); // this can be flaky (?)

    CHECK(nc::utility::NativeFSManager::SameVolume(fsm.VolumeFromPath(p1), info1_initial));
    CHECK(nc::utility::NativeFSManager::SameVolume(fsm.VolumeFromPath(p2), info2_initial));

    REQUIRE(nc::utility::NativeFSManagerTestPeer::WaitForInitialEnrichments(fsm, std::chrono::milliseconds{5000}));

    const auto info1 = fsm.VolumeFromFD(fd1);
    const auto info2 = fsm.VolumeFromFD(fd2);
    REQUIRE(info1 != nullptr);
    REQUIRE(info2 != nullptr);

    const auto info1_p = fsm.VolumeFromPath(p1);
    CHECK(info1_p == info1);

    const auto info2_p = fsm.VolumeFromPath(p2);
    CHECK(info2_p == info2);
}

TEST_CASE(PREFIX "Initial local volume enrichment populates metadata and updates firmlink lookup")
{
    using namespace std::chrono_literals;
    using nc::utility::NativeFSManager;
    using nc::utility::NativeFSManagerTestPeer;

    NativeFSManagerImpl fsm;

    // Immediate stub state must already expose kernel identity and non-ejectable system flags.
    CHECK_FALSE(fsm.IsVolumeContainingPathEjectable("/"));
    CHECK_FALSE(fsm.IsVolumeContainingPathEjectable("/Users"));
    const auto root_stub = fsm.VolumeFromMountPoint("/");
    REQUIRE(root_stub != nullptr);
    CHECK(root_stub->mount_flags.local);
    CHECK(root_stub->mount_flags.internal);
    CHECK(root_stub->verbose.url != nil);

    REQUIRE(NativeFSManagerTestPeer::WaitForInitialEnrichments(fsm, 5000ms));

    const auto root_enriched = fsm.VolumeFromMountPoint("/");
    REQUIRE(root_enriched != nullptr);
    CHECK_FALSE(root_enriched->verbose.name.empty());
    CHECK(root_enriched->verbose.url != nil);
    CHECK(NativeFSManager::SameVolume(root_stub, root_enriched));

    if( const auto data_enriched = fsm.VolumeFromMountPoint("/System/Volumes/Data") ) {
        CHECK(data_enriched->mount_flags.internal);
        CHECK(data_enriched->interfaces.has_trash);
        if( std::filesystem::exists("/Applications/") ) {
            const auto apps_vol = fsm.VolumeFromPathFast("/Applications/");
            CHECK(apps_vol == data_enriched);
        }
    }

    // SameVolume compares identity across snapshots and rejects distinct mounts or nulls.
    auto a = std::make_shared<NativeFileSystemInfo>();
    a->mounted_at_path = "/Volumes/DiskA";
    a->basic.dev_id = 42;
    a->basic.fs_id = {{11, 22}};
    auto b = std::make_shared<NativeFileSystemInfo>();
    b->mounted_at_path = a->mounted_at_path;
    b->basic.dev_id = a->basic.dev_id;
    b->basic.fs_id = a->basic.fs_id;
    CHECK(NativeFSManager::SameVolume(a, a));
    CHECK(NativeFSManager::SameVolume(a, b));
    b->basic.fs_id = {{11, 23}};
    CHECK_FALSE(NativeFSManager::SameVolume(a, b));
    b->basic.fs_id = {{11, 22}};
    b->basic.dev_id = 43;
    CHECK_FALSE(NativeFSManager::SameVolume(a, b));
    b->basic.dev_id = 42;
    b->mounted_at_path = "/Volumes/DiskB";
    CHECK_FALSE(NativeFSManager::SameVolume(a, b));
    CHECK_FALSE(NativeFSManager::SameVolume(a, nullptr));
    CHECK_FALSE(NativeFSManager::SameVolume(nullptr, nullptr));
}

TEST_CASE(PREFIX "NotifyWillUnmount dispatches C++ observers and Cocoa notification")
{
    NativeFSManagerImpl fsm;
    std::vector<std::string> observed_cpp;
    const uint64_t t1 = fsm.AddWillUnmountObserver([&](const std::string &_p) { observed_cpp.push_back(_p); });
    const uint64_t t2 =
        fsm.AddWillUnmountObserver([&](const std::string &_p) { observed_cpp.push_back("second:" + _p); });
    REQUIRE(t1 != 0);
    REQUIRE(t2 != 0);

    __block std::string observed_ns;
    NSString *const notif_name =
        [[NSString alloc] initWithBytes:nc::utility::NativeFSManager::VolumeWillUnmountNotification.data()
                                 length:nc::utility::NativeFSManager::VolumeWillUnmountNotification.size()
                               encoding:NSUTF8StringEncoding];
    id ns_token = [NSNotificationCenter.defaultCenter addObserverForName:notif_name
                                                                  object:nil
                                                                   queue:nil
                                                              usingBlock:^(NSNotification *_note) {
                                                                NSString *const p = _note.userInfo[@"path"];
                                                                if( p != nil )
                                                                    observed_ns = p.UTF8String;
                                                              }];
    const auto remove_ns = at_scope_end([&] { [NSNotificationCenter.defaultCenter removeObserver:ns_token]; });

    fsm.RemoveWillUnmountObserver(t2);
    fsm.NotifyWillUnmount("/Volumes/TestExternalDrive");

    REQUIRE(observed_cpp.size() == 1);
    CHECK(observed_cpp[0] == "/Volumes/TestExternalDrive");
    CHECK(observed_ns == "/Volumes/TestExternalDrive");

    // Verify background-thread NotifyWillUnmount does not crash or assert on main queue.
    std::thread bg([&] { fsm.NotifyWillUnmount("/Volumes/BackgroundDrive"); });
    bg.join();
    REQUIRE(observed_cpp.size() == 2);
    CHECK(observed_cpp[1] == "/Volumes/BackgroundDrive");

    fsm.RemoveWillUnmountObserver(t1);
}

TEST_CASE(PREFIX "MatchesDiskIdentity enforces BSD name and volume UUID validation")
{
    // Local BSD mounts require an exact non-empty BSD device match.
    CHECK(NativeFSManagerImpl::MatchesDiskIdentity("disk4s1", "disk4s1", std::nullopt, std::nullopt));
    CHECK_FALSE(NativeFSManagerImpl::MatchesDiskIdentity("disk4s1", "", std::nullopt, std::nullopt));
    CHECK_FALSE(NativeFSManagerImpl::MatchesDiskIdentity("disk4s1", "disk5s1", std::nullopt, std::nullopt));
    CHECK_FALSE(NativeFSManagerImpl::MatchesDiskIdentity("", "", std::nullopt, std::nullopt));
    CHECK_FALSE(NativeFSManagerImpl::MatchesDiskIdentity("", "disk4s1", std::nullopt, std::nullopt));

    // Non-BSD mounts (e.g. SMB/NFS/WebDAV/AFP/macFUSE) have no expected BSD name and must match an
    // empty actual BSD name, while still rejecting a local /dev/disk* later mounted at the same path.
    CHECK(NativeFSManagerImpl::MatchesDiskIdentity(std::nullopt, "", std::nullopt, std::nullopt));
    CHECK_FALSE(NativeFSManagerImpl::MatchesDiskIdentity(std::nullopt, "disk5s1", std::nullopt, std::nullopt));

    CHECK(NativeFSManagerImpl::MatchesDiskIdentity("disk4s1", "disk4s1", "UUID-1", "UUID-1", false));
    CHECK_FALSE(NativeFSManagerImpl::MatchesDiskIdentity("disk4s1", "disk4s1", "UUID-1", "UUID-2", false));
    CHECK_FALSE(NativeFSManagerImpl::MatchesDiskIdentity("disk4s1", "disk4s1", "UUID-1", std::nullopt, false));
    CHECK_FALSE(NativeFSManagerImpl::MatchesDiskIdentity("disk4s1", "disk4s1", "", "UUID-1", false));

    // When _require_uuid is true (APFS async re-check), both UUIDs must be present, non-empty, and identical.
    CHECK(NativeFSManagerImpl::MatchesDiskIdentity("disk4s1", "disk4s1", "UUID-1", "UUID-1", true));
    CHECK_FALSE(NativeFSManagerImpl::MatchesDiskIdentity("disk4s1", "disk4s1", std::nullopt, std::nullopt, true));
    CHECK_FALSE(NativeFSManagerImpl::MatchesDiskIdentity("disk4s1", "disk4s1", "UUID-1", std::nullopt, true));
    CHECK_FALSE(NativeFSManagerImpl::MatchesDiskIdentity("disk4s1", "disk4s1", std::nullopt, "UUID-1", true));
    CHECK_FALSE(NativeFSManagerImpl::MatchesDiskIdentity("disk4s1", "disk4s1", "", "", true));
    CHECK_FALSE(NativeFSManagerImpl::MatchesDiskIdentity("disk4s1", "disk4s1", "UUID-1", "UUID-2", true));
    CHECK_FALSE(NativeFSManagerImpl::MatchesDiskIdentity(std::nullopt, "", std::nullopt, std::nullopt, true));
}

TEST_CASE(PREFIX "VolumePathsMatch normalizes Unicode NFC/NFD and trailing slashes without filesystem I/O")
{
    using nc::utility::VolumePathsMatch;

    // Exact paths and trailing slashes.
    CHECK(VolumePathsMatch("/Volumes/Share", "/Volumes/Share"));
    CHECK(VolumePathsMatch("/Volumes/Share/", "/Volumes/Share"));
    CHECK(VolumePathsMatch("/Volumes/Share///", "/Volumes/Share/"));
    CHECK(VolumePathsMatch("/", "/"));
    CHECK(VolumePathsMatch("/", "///"));

    // Unicode NFC vs NFD decomposition (Latin accented and Hangul syllables).
    CHECK(VolumePathsMatch("/Volumes/Caf\xc3\xa9", "/Volumes/Cafe\xcc\x81"));
    CHECK(VolumePathsMatch("/Volumes/Caf\xc3\xa9/", "/Volumes/Cafe\xcc\x81"));
    CHECK(VolumePathsMatch("/Volumes/\xed\x95\x9c\xea\xb8\x80",
                           "/Volumes/\xe1\x84\x92\xe1\x85\xa1\xe1\x86\xab\xe1\x84\x80\xe1\x85\xb3\xe1\x86\xaf"));

    // Pure in-memory comparison: must NOT resolve filesystem symlinks via lstat/weakly_canonical.
    CHECK_FALSE(VolumePathsMatch("/var", "/private/var"));
    CHECK_FALSE(VolumePathsMatch("/var/", "/private/var"));

    const TempTestDir tmp_dir;
    const auto real_dir = tmp_dir.directory / "Caf\xc3\xa9";
    const auto link_dir = tmp_dir.directory / "cafe_link";
    std::filesystem::create_directory(real_dir);
    std::filesystem::create_directory_symlink(real_dir, link_dir);
    CHECK_FALSE(VolumePathsMatch(link_dir.native(), (tmp_dir.directory / "Cafe\xcc\x81").native()));

    // Mismatched and empty paths must fail.
    CHECK_FALSE(VolumePathsMatch("/Volumes/ShareA", "/Volumes/ShareB"));
    CHECK_FALSE(VolumePathsMatch("/Volumes/Share", "/Volumes/Share2"));
    CHECK_FALSE(VolumePathsMatch("/", "/Volumes/Share"));
    CHECK_FALSE(VolumePathsMatch("", ""));
    CHECK_FALSE(VolumePathsMatch("", "/"));
    CHECK_FALSE(VolumePathsMatch("/Volumes/Share", ""));
}

static struct statfs MakeStatfsEntry(std::string_view _mnton, std::string_view _mntfrom, int32_t _fsid0, int32_t _fsid1)
{
    struct statfs entry{};
    strlcpy(entry.f_mntonname, std::string{_mnton}.c_str(), sizeof(entry.f_mntonname));
    strlcpy(entry.f_mntfromname, std::string{_mntfrom}.c_str(), sizeof(entry.f_mntfromname));
    entry.f_fsid.val[0] = _fsid0;
    entry.f_fsid.val[1] = _fsid1;
    return entry;
}

TEST_CASE(PREFIX "MatchesNetworkMountEntry requires matching path, mount source, and fs_id")
{
    using nc::utility::MatchesNetworkMountEntry;

    NativeFileSystemInfo expected;
    expected.mounted_at_path = "/Volumes/Caf\xc3\xa9";
    expected.mounted_from_name = "//user@nas.local/ShareA";
    expected.basic.fs_id = {{42, 7}};

    // Exact match and NFC/NFD + trailing-slash path equivalence.
    CHECK(
        MatchesNetworkMountEntry(expected, MakeStatfsEntry("/Volumes/Caf\xc3\xa9", "//user@nas.local/ShareA", 42, 7)));
    CHECK(
        MatchesNetworkMountEntry(expected, MakeStatfsEntry("/Volumes/Cafe\xcc\x81", "//user@nas.local/ShareA", 42, 7)));
    CHECK(MatchesNetworkMountEntry(expected,
                                   MakeStatfsEntry("/Volumes/Cafe\xcc\x81/", "//user@nas.local/ShareA", 42, 7)));

    // Same mount path with different fs_id (replacement mount) must be rejected.
    CHECK_FALSE(
        MatchesNetworkMountEntry(expected, MakeStatfsEntry("/Volumes/Caf\xc3\xa9", "//user@nas.local/ShareA", 43, 7)));
    CHECK_FALSE(
        MatchesNetworkMountEntry(expected, MakeStatfsEntry("/Volumes/Caf\xc3\xa9", "//user@nas.local/ShareA", 42, 8)));

    // Same mount path and fs_id with different mounted_from_name must be rejected.
    CHECK_FALSE(
        MatchesNetworkMountEntry(expected, MakeStatfsEntry("/Volumes/Caf\xc3\xa9", "//user@nas.local/ShareB", 42, 7)));

    // Different mount path with same source and fs_id must be rejected.
    CHECK_FALSE(
        MatchesNetworkMountEntry(expected, MakeStatfsEntry("/Volumes/Other", "//user@nas.local/ShareA", 42, 7)));

    // Empty fields must fail closed.
    CHECK_FALSE(MatchesNetworkMountEntry(expected, MakeStatfsEntry("", "//user@nas.local/ShareA", 42, 7)));
    CHECK_FALSE(MatchesNetworkMountEntry(expected, MakeStatfsEntry("/Volumes/Caf\xc3\xa9", "", 42, 7)));

    NativeFileSystemInfo empty_source;
    empty_source.mounted_at_path = "/Volumes/Share";
    empty_source.basic.fs_id = {{42, 7}};
    CHECK_FALSE(MatchesNetworkMountEntry(empty_source, MakeStatfsEntry("/Volumes/Share", "", 42, 7)));
}

TEST_CASE(PREFIX "In-flight OnDidMount superseded by OnDidUnmount or failure does not resurrect or leak")
{
    using namespace std::chrono_literals;
    using nc::utility::NativeFSManagerTestPeer;

    const std::string mount_path = "/Volumes/NCUT_RaceUnmount";
    NativeFSManagerImpl fsm;

    std::mutex gate_mutex;
    std::condition_variable gate_cv;
    bool entered = false;
    bool release = false;

    const auto cleanup = at_scope_end([&] {
        {
            const std::lock_guard lock{gate_mutex};
            release = true;
        }
        gate_cv.notify_all();
        NativeFSManagerTestPeer::WaitForAsyncMountsUnconditionally(fsm);
        NativeFSManagerTestPeer::SetInfoFetcher(fsm, nullptr);
    });

    NativeFSManagerTestPeer::SetInfoFetcher(fsm, [&](NativeFileSystemInfo &_vol) {
        if( _vol.mounted_at_path != mount_path )
            return false;
        {
            std::unique_lock lock{gate_mutex};
            entered = true;
            gate_cv.notify_all();
            gate_cv.wait_for(lock, 5s, [&] { return release; });
        }
        _vol.mounted_from_name = "//nas/unmount_race";
        _vol.basic.fs_id = {{100, 1}};
        return true;
    });

    NativeFSManagerTestPeer::OnDidMount(fsm, mount_path);
    {
        std::unique_lock lock{gate_mutex};
        REQUIRE(gate_cv.wait_for(lock, 5s, [&] { return entered; }));
    }

    // Unmount arrives while OnDidMount's off-lock fetch is still running.
    NativeFSManagerTestPeer::OnDidUnmount(fsm, mount_path);

    {
        const std::lock_guard lock{gate_mutex};
        release = true;
    }
    gate_cv.notify_all();

    REQUIRE(NativeFSManagerTestPeer::WaitForAsyncMounts(fsm, 5000ms));
    CHECK(fsm.VolumeFromMountPoint(mount_path) == nullptr);
    const auto fast = fsm.VolumeFromPathFast(mount_path + "/file.txt");
    CHECK((fast == nullptr || fast->mounted_at_path != mount_path));
    CHECK(NativeFSManagerTestPeer::PendingMountCount(fsm) == 0);

    // Failed GetAllInfos must also erase its pending_mounts entry so the map never leaks.
    NativeFSManagerTestPeer::SetInfoFetcher(fsm, [](NativeFileSystemInfo &) { return false; });
    NativeFSManagerTestPeer::OnDidMount(fsm, "/Volumes/NCUT_FailMount");
    REQUIRE(NativeFSManagerTestPeer::WaitForAsyncMounts(fsm, 5000ms));
    CHECK(fsm.VolumeFromMountPoint("/Volumes/NCUT_FailMount") == nullptr);
    CHECK(NativeFSManagerTestPeer::PendingMountCount(fsm) == 0);
}

TEST_CASE(PREFIX "In-flight OnDidMount superseded by OnDidRename does not resurrect old or overwrite new path")
{
    using namespace std::chrono_literals;
    using nc::utility::NativeFSManagerTestPeer;

    SECTION("Pending OnDidMount at old_path is invalidated by OnDidRename")
    {
        const std::string old_path = "/Volumes/NCUT_RenameRaceOld";
        const std::string new_path = "/Volumes/NCUT_RenameRaceNew";
        NativeFSManagerImpl fsm;

        std::mutex gate_mutex;
        std::condition_variable gate_cv;
        bool old_entered = false;
        bool release_old = false;

        const auto cleanup = at_scope_end([&] {
            {
                const std::lock_guard lock{gate_mutex};
                release_old = true;
            }
            gate_cv.notify_all();
            NativeFSManagerTestPeer::WaitForAsyncMountsUnconditionally(fsm);
            NativeFSManagerTestPeer::SetInfoFetcher(fsm, nullptr);
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.0, false);
        });

        NativeFSManagerTestPeer::SetInfoFetcher(fsm, [&](NativeFileSystemInfo &_vol) {
            if( _vol.mounted_at_path == old_path ) {
                {
                    std::unique_lock lock{gate_mutex};
                    old_entered = true;
                    gate_cv.notify_all();
                    gate_cv.wait_for(lock, 5s, [&] { return release_old; });
                }
                _vol.mounted_from_name = "//nas/stale_old";
                _vol.basic.fs_id = {{200, 1}};
                return true;
            }
            if( _vol.mounted_at_path == new_path ) {
                _vol.mounted_from_name = "//nas/renamed_new";
                _vol.basic.fs_id = {{200, 1}};
                return true;
            }
            return false;
        });

        NativeFSManagerTestPeer::OnDidMount(fsm, old_path);
        {
            std::unique_lock lock{gate_mutex};
            REQUIRE(gate_cv.wait_for(lock, 5s, [&] { return old_entered; }));
        }

        NativeFSManagerTestPeer::OnDidRename(fsm, old_path, new_path);

        {
            const std::lock_guard lock{gate_mutex};
            release_old = true;
        }
        gate_cv.notify_all();

        REQUIRE(NativeFSManagerTestPeer::WaitForAsyncMounts(fsm, 5000ms));
        CHECK(fsm.VolumeFromMountPoint(old_path) == nullptr);
        const auto renamed = fsm.VolumeFromMountPoint(new_path);
        REQUIRE(renamed != nullptr);
        CHECK(renamed->mounted_from_name == "//nas/renamed_new");
        CHECK(NativeFSManagerTestPeer::PendingMountCount(fsm) == 0);
    }

    SECTION("Pending OnDidMount at new_path is invalidated by OnDidRename targeting new_path")
    {
        const std::string src_path = "/Volumes/NCUT_RenameSrc";
        const std::string dst_path = "/Volumes/NCUT_RenameDst";
        NativeFSManagerImpl fsm;

        std::mutex gate_mutex;
        std::condition_variable gate_cv;
        bool stale_dst_entered = false;
        bool release_stale_dst = false;
        int dst_fetch_count = 0;

        const auto cleanup = at_scope_end([&] {
            {
                const std::lock_guard lock{gate_mutex};
                release_stale_dst = true;
            }
            gate_cv.notify_all();
            NativeFSManagerTestPeer::WaitForAsyncMountsUnconditionally(fsm);
            NativeFSManagerTestPeer::SetInfoFetcher(fsm, nullptr);
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.0, false);
        });

        NativeFSManagerTestPeer::SetInfoFetcher(fsm, [&](NativeFileSystemInfo &_vol) {
            if( _vol.mounted_at_path == src_path ) {
                _vol.mounted_from_name = "//nas/src_vol";
                _vol.basic.fs_id = {{210, 1}};
                return true;
            }
            if( _vol.mounted_at_path == dst_path ) {
                int call_idx = 0;
                {
                    std::unique_lock lock{gate_mutex};
                    call_idx = ++dst_fetch_count;
                    if( call_idx == 1 ) {
                        stale_dst_entered = true;
                        gate_cv.notify_all();
                        gate_cv.wait_for(lock, 5s, [&] { return release_stale_dst; });
                    }
                }
                _vol.mounted_from_name = call_idx == 1 ? "//nas/stale_dst" : "//nas/renamed_from_src";
                _vol.basic.fs_id = {{call_idx == 1 ? 211 : 210, 1}};
                return true;
            }
            return false;
        });

        // Seed src_path first.
        NativeFSManagerTestPeer::OnDidMount(fsm, src_path);
        REQUIRE(NativeFSManagerTestPeer::WaitForAsyncMounts(fsm, 5000ms));
        REQUIRE(fsm.VolumeFromMountPoint(src_path) != nullptr);

        // Start a slow OnDidMount at dst_path, pause it mid-flight, then rename src_path -> dst_path.
        NativeFSManagerTestPeer::OnDidMount(fsm, dst_path);
        {
            std::unique_lock lock{gate_mutex};
            REQUIRE(gate_cv.wait_for(lock, 5s, [&] { return stale_dst_entered; }));
        }

        NativeFSManagerTestPeer::OnDidRename(fsm, src_path, dst_path);

        {
            const std::lock_guard lock{gate_mutex};
            release_stale_dst = true;
        }
        gate_cv.notify_all();

        REQUIRE(NativeFSManagerTestPeer::WaitForAsyncMounts(fsm, 5000ms));
        CHECK(fsm.VolumeFromMountPoint(src_path) == nullptr);
        const auto dst = fsm.VolumeFromMountPoint(dst_path);
        REQUIRE(dst != nullptr);
        CHECK(dst->mounted_from_name == "//nas/renamed_from_src");
        CHECK(NativeFSManagerTestPeer::PendingMountCount(fsm) == 0);
    }
}

TEST_CASE(PREFIX "OnDidRename preserves replacement volume at old_path and respects unmount of new_path")
{
    using namespace std::chrono_literals;
    using nc::utility::NativeFSManagerTestPeer;

    SECTION("Replacement volume mounted at old_path during off-lock rename fetch is not erased")
    {
        const std::string old_path = "/Volumes/NCUT_ReplaceOld";
        const std::string new_path = "/Volumes/NCUT_ReplaceNew";
        std::mutex unmount_mutex;
        std::vector<std::string> unmounted_paths;
        NativeFSManagerImpl fsm;
        const uint64_t unmount_ticket = fsm.AddWillUnmountObserver([&](const std::string &_path) {
            const std::lock_guard lock{unmount_mutex};
            unmounted_paths.push_back(_path);
        });

        std::mutex gate_mutex;
        std::condition_variable gate_cv;
        bool rename_entered = false;
        bool release_rename = false;
        int old_mount_count = 0;
        std::thread rename_thread;

        const auto cleanup = at_scope_end([&] {
            {
                const std::lock_guard lock{gate_mutex};
                release_rename = true;
            }
            gate_cv.notify_all();
            if( rename_thread.joinable() )
                rename_thread.join();
            NativeFSManagerTestPeer::WaitForAsyncMountsUnconditionally(fsm);
            NativeFSManagerTestPeer::SetInfoFetcher(fsm, nullptr);
            fsm.RemoveWillUnmountObserver(unmount_ticket);
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.0, false);
        });

        NativeFSManagerTestPeer::SetInfoFetcher(fsm, [&](NativeFileSystemInfo &_vol) {
            if( _vol.mounted_at_path == old_path ) {
                int idx = 0;
                {
                    const std::lock_guard lock{gate_mutex};
                    idx = ++old_mount_count;
                }
                _vol.mounted_from_name = idx == 1 ? "//nas/original" : "//nas/replacement";
                _vol.basic.fs_id = {{idx == 1 ? 300 : 301, 1}};
                return true;
            }
            if( _vol.mounted_at_path == new_path ) {
                {
                    std::unique_lock lock{gate_mutex};
                    rename_entered = true;
                    gate_cv.notify_all();
                    gate_cv.wait_for(lock, 5s, [&] { return release_rename; });
                }
                _vol.mounted_from_name = "//nas/original_renamed";
                _vol.basic.fs_id = {{300, 1}};
                return true;
            }
            return false;
        });

        NativeFSManagerTestPeer::OnDidMount(fsm, old_path);
        REQUIRE(NativeFSManagerTestPeer::WaitForAsyncMounts(fsm, 5000ms));
        const auto original = fsm.VolumeFromMountPoint(old_path);
        REQUIRE(original != nullptr);
        REQUIRE(original->mounted_from_name == "//nas/original");

        rename_thread = std::thread([&] { NativeFSManagerTestPeer::OnDidRename(fsm, old_path, new_path); });
        {
            std::unique_lock lock{gate_mutex};
            REQUIRE(gate_cv.wait_for(lock, 5s, [&] { return rename_entered; }));
        }

        // Old volume must already be removed and its will-unmount notification delivered before
        // off-lock fetch starts, so mounting a replacement volume at old_path cannot trigger a
        // subsequent unmount/teardown notification on old_path.
        CHECK(fsm.VolumeFromMountPoint(old_path) == nullptr);
        {
            const std::lock_guard lock{unmount_mutex};
            REQUIRE(unmounted_paths == std::vector<std::string>{old_path});
            unmounted_paths.clear();
        }

        // Mount a replacement volume at old_path while OnDidRename is still fetching info for new_path.
        NativeFSManagerTestPeer::OnDidMount(fsm, old_path);
        REQUIRE(NativeFSManagerTestPeer::WaitForAsyncMounts(fsm, 5000ms));
        const auto replacement = fsm.VolumeFromMountPoint(old_path);
        REQUIRE(replacement != nullptr);
        REQUIRE(replacement != original);
        REQUIRE(replacement->mounted_from_name == "//nas/replacement");

        {
            const std::lock_guard lock{gate_mutex};
            release_rename = true;
        }
        gate_cv.notify_all();
        rename_thread.join();

        // Replacement volume at old_path must remain intact with no post-replacement unmount
        // notification, and the renamed volume must exist at new_path.
        {
            const std::lock_guard lock{unmount_mutex};
            CHECK(unmounted_paths.empty());
        }
        CHECK(fsm.VolumeFromMountPoint(old_path) == replacement);
        CHECK(fsm.VolumeFromPathFast(old_path + "/file.txt") == replacement);
        const auto renamed = fsm.VolumeFromMountPoint(new_path);
        REQUIRE(renamed != nullptr);
        CHECK(renamed->mounted_from_name == "//nas/original_renamed");
        CHECK(NativeFSManagerTestPeer::PendingMountCount(fsm) == 0);
    }

    SECTION("Unmount of new_path during off-lock rename fetch prevents resurrecting new_path")
    {
        const std::string old_path = "/Volumes/NCUT_RenameUnmountOld";
        const std::string new_path = "/Volumes/NCUT_RenameUnmountNew";
        NativeFSManagerImpl fsm;

        std::mutex gate_mutex;
        std::condition_variable gate_cv;
        bool rename_entered = false;
        bool release_rename = false;
        std::thread rename_thread;

        const auto cleanup = at_scope_end([&] {
            {
                const std::lock_guard lock{gate_mutex};
                release_rename = true;
            }
            gate_cv.notify_all();
            if( rename_thread.joinable() )
                rename_thread.join();
            NativeFSManagerTestPeer::WaitForAsyncMountsUnconditionally(fsm);
            NativeFSManagerTestPeer::SetInfoFetcher(fsm, nullptr);
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.0, false);
        });

        NativeFSManagerTestPeer::SetInfoFetcher(fsm, [&](NativeFileSystemInfo &_vol) {
            if( _vol.mounted_at_path == old_path ) {
                _vol.mounted_from_name = "//nas/old2";
                _vol.basic.fs_id = {{400, 1}};
                return true;
            }
            if( _vol.mounted_at_path == new_path ) {
                {
                    std::unique_lock lock{gate_mutex};
                    rename_entered = true;
                    gate_cv.notify_all();
                    gate_cv.wait_for(lock, 5s, [&] { return release_rename; });
                }
                _vol.mounted_from_name = "//nas/new2";
                _vol.basic.fs_id = {{400, 1}};
                return true;
            }
            return false;
        });

        NativeFSManagerTestPeer::OnDidMount(fsm, old_path);
        REQUIRE(NativeFSManagerTestPeer::WaitForAsyncMounts(fsm, 5000ms));
        REQUIRE(fsm.VolumeFromMountPoint(old_path) != nullptr);

        rename_thread = std::thread([&] { NativeFSManagerTestPeer::OnDidRename(fsm, old_path, new_path); });
        {
            std::unique_lock lock{gate_mutex};
            REQUIRE(gate_cv.wait_for(lock, 5s, [&] { return rename_entered; }));
        }

        // Unmount new_path before OnDidRename finishes off-lock fetch.
        NativeFSManagerTestPeer::OnDidUnmount(fsm, new_path);

        {
            const std::lock_guard lock{gate_mutex};
            release_rename = true;
        }
        gate_cv.notify_all();
        rename_thread.join();

        CHECK(fsm.VolumeFromMountPoint(old_path) == nullptr);
        CHECK(fsm.VolumeFromMountPoint(new_path) == nullptr);
        CHECK(NativeFSManagerTestPeer::PendingMountCount(fsm) == 0);
    }

    SECTION("Same-path rename preserves volume without firing unmount notification")
    {
        const std::string path = "/Volumes/NCUT_SamePathRename";
        std::mutex unmount_mutex;
        std::vector<std::string> unmounted_paths;
        NativeFSManagerImpl fsm;
        const uint64_t unmount_ticket = fsm.AddWillUnmountObserver([&](const std::string &_p) {
            const std::lock_guard lock{unmount_mutex};
            unmounted_paths.push_back(_p);
        });

        __block std::vector<std::string> ns_unmounted_paths;
        NSString *const notif_name =
            [[NSString alloc] initWithBytes:nc::utility::NativeFSManager::VolumeWillUnmountNotification.data()
                                     length:nc::utility::NativeFSManager::VolumeWillUnmountNotification.size()
                                   encoding:NSUTF8StringEncoding];
        id ns_token = [NSNotificationCenter.defaultCenter addObserverForName:notif_name
                                                                      object:nil
                                                                       queue:nil
                                                                  usingBlock:^(NSNotification *_note) {
                                                                    NSString *const p = _note.userInfo[@"path"];
                                                                    if( p != nil )
                                                                        ns_unmounted_paths.emplace_back(p.UTF8String);
                                                                  }];

        const auto cleanup = at_scope_end([&] {
            NativeFSManagerTestPeer::WaitForAsyncMountsUnconditionally(fsm);
            NativeFSManagerTestPeer::SetInfoFetcher(fsm, nullptr);
            fsm.RemoveWillUnmountObserver(unmount_ticket);
            [NSNotificationCenter.defaultCenter removeObserver:ns_token];
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.0, false);
        });

        NativeFSManagerTestPeer::SetInfoFetcher(fsm, [&](NativeFileSystemInfo &_vol) {
            if( _vol.mounted_at_path != path )
                return false;
            _vol.mounted_from_name = "//nas/same_path";
            _vol.verbose.name = "Macintosh HD";
            _vol.basic.fs_id = {{500, 1}};
            return true;
        });

        NativeFSManagerTestPeer::OnDidMount(fsm, path);
        REQUIRE(NativeFSManagerTestPeer::WaitForAsyncMounts(fsm, 5000ms));
        const auto initial = fsm.VolumeFromMountPoint(path);
        REQUIRE(initial != nullptr);
        CHECK(initial->verbose.name == "Macintosh HD");

        // When off-lock fetch fails on same-path rename, volume must stay intact with no unmount notification.
        NativeFSManagerTestPeer::SetInfoFetcher(fsm, [](NativeFileSystemInfo &) { return false; });
        NativeFSManagerTestPeer::OnDidRename(fsm, path, path);
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.0, false);

        {
            const std::lock_guard lock{unmount_mutex};
            CHECK(unmounted_paths.empty());
        }
        CHECK(ns_unmounted_paths.empty());
        CHECK(fsm.VolumeFromMountPoint(path) == initial);
        CHECK(fsm.VolumeFromPathFast(path + "/file.txt") == initial);
        CHECK(NativeFSManagerTestPeer::PendingMountCount(fsm) == 0);

        // When off-lock fetch succeeds on same-path rename, volume must be updated in place with no unmount
        // notification.
        NativeFSManagerTestPeer::SetInfoFetcher(fsm, [&](NativeFileSystemInfo &_vol) {
            if( _vol.mounted_at_path != path )
                return false;
            _vol.mounted_from_name = "//nas/same_path";
            _vol.verbose.name = "My Mac";
            _vol.basic.fs_id = {{500, 1}};
            return true;
        });
        NativeFSManagerTestPeer::OnDidRename(fsm, path, path);
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.0, false);

        {
            const std::lock_guard lock{unmount_mutex};
            CHECK(unmounted_paths.empty());
        }
        CHECK(ns_unmounted_paths.empty());
        const auto updated = fsm.VolumeFromMountPoint(path);
        REQUIRE(updated != nullptr);
        CHECK(updated != initial);
        CHECK(updated->verbose.name == "My Mac");
        CHECK(fsm.VolumeFromPathFast(path + "/file.txt") == updated);
        const auto all_volumes = fsm.Volumes();
        CHECK(std::ranges::count_if(all_volumes, [&](const auto &_v) { return _v->mounted_at_path == path; }) == 1);
        CHECK(NativeFSManagerTestPeer::PendingMountCount(fsm) == 0);
    }
}

TEST_CASE(PREFIX "EjectVolumeContainingPath is safe when NativeFSManagerImpl is destroyed immediately")
{
    {
        NativeFSManagerImpl fsm;
        CHECK_FALSE(fsm.IsVolumeContainingPathEjectable("/"));
        CHECK_FALSE(fsm.IsVolumeContainingPathEjectable("/nonexistent_volume_path_12345"));
        fsm.EjectVolumeContainingPath("/");
        fsm.EjectVolumeContainingPath("/nonexistent_volume_path_12345");
    }
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
}

TEST_CASE(PREFIX "Can detect filesystem mounts and unmounts")
{
    using namespace std::chrono_literals;
    const TempTestDir tmp_dir;
    const auto dmg_path = tmp_dir.directory / "tmp_image.dmg";

    NativeFSManagerImpl fsm;
    const auto create_cmd = "/usr/bin/hdiutil create -size 1m -fs HFS+ "
                            "-volname SomethingWickedThisWayComes12345 " +
                            dmg_path.native();
    const auto mount_cmd = "/usr/bin/hdiutil attach " + dmg_path.native();
    auto unmount_cmd = "/usr/bin/hdiutil detach /Volumes/SomethingWickedThisWayComes12345";
    auto volume_path = "/Volumes/SomethingWickedThisWayComes12345";

    {
        REQUIRE(Execute(create_cmd) == 0);
        REQUIRE(Execute(mount_cmd) == 0);
        const auto unmount = at_scope_end([&] { Execute(unmount_cmd); });

        const auto predicate = [&]() -> bool {
            auto volumes = fsm.Volumes();
            return std::ranges::any_of(volumes,
                                       [&](const auto &volume) { return volume->mounted_at_path == volume_path; });
        };
        REQUIRE(runMainLoopUntilExpectationOrTimeout(10s, predicate));

        auto volume = fsm.VolumeFromMountPoint(volume_path);
        REQUIRE(volume);
        CHECK(volume->mounted_at_path == volume_path);
        CHECK(volume->fs_type_name == "hfs");
        CHECK(volume->basic.total_bytes == 1007616);
    }

    const auto predicate = [&]() -> bool {
        auto volumes = fsm.Volumes();
        return std::ranges::none_of(volumes,
                                    [&](const auto &volume) { return volume->mounted_at_path == volume_path; });
    };
    REQUIRE(runMainLoopUntilExpectationOrTimeout(10s, predicate));
}

TEST_CASE(PREFIX "Can detect filesystem renames", "[.diskutil]")
{
    using namespace std::chrono_literals;
    const TempTestDir tmp_dir;
    const auto dmg_path = tmp_dir.directory / "tmp_image.dmg";

    const auto create_cmd = "/usr/bin/hdiutil create -size 1m -fs HFS+ "
                            "-volname SomethingWickedThisWayComes12345 " +
                            dmg_path.native();
    const auto mount_cmd = "/usr/bin/hdiutil attach " + dmg_path.native();
    auto rename_cmd = "/usr/sbin/diskutil rename /Volumes/SomethingWickedThisWayComes12345 "
                      "SomethingWickedThisWayComes123456";
    auto unmount_cmd = "/usr/bin/hdiutil detach /Volumes/SomethingWickedThisWayComes123456";
    auto volume_path_old = "/Volumes/SomethingWickedThisWayComes12345";
    auto volume_path_new = "/Volumes/SomethingWickedThisWayComes123456";

    REQUIRE(Execute(create_cmd) == 0); // Flaky!

    NativeFSManagerImpl fsm;
    const auto predicate_old = [&]() -> bool {
        auto volumes = fsm.Volumes();
        return std::ranges::any_of(volumes,
                                   [&](const auto &volume) { return volume->mounted_at_path == volume_path_old; });
    };
    const auto predicate_new = [&]() -> bool {
        auto volumes = fsm.Volumes();
        return std::ranges::any_of(volumes,
                                   [&](const auto &volume) { return volume->mounted_at_path == volume_path_new; });
    };
    REQUIRE(predicate_old() == false);
    REQUIRE(predicate_new() == false);

    REQUIRE(Execute(mount_cmd) == 0);
    const auto unmount = at_scope_end([&] { Execute(unmount_cmd); });

    REQUIRE(runMainLoopUntilExpectationOrTimeout(10s, predicate_old));
    REQUIRE(predicate_new() == false);

    REQUIRE(Execute(rename_cmd) == 0);

    REQUIRE(runMainLoopUntilExpectationOrTimeout(10s, predicate_new));
    REQUIRE(predicate_old() == false);
}

bool runMainLoopUntilExpectationOrTimeout(std::chrono::nanoseconds _timeout, std::function<bool()> _expectation)
{
    dispatch_assert_main_queue();
    assert(_timeout.count() > 0);
    assert(_expectation);
    const auto start_tp = std::chrono::steady_clock::now();
    const auto time_slice = 1. / 100.; // 10 ms;
    while( true ) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, time_slice, false);
        if( std::chrono::steady_clock::now() - start_tp > _timeout )
            return false;
        if( _expectation() )
            return true;
    }
}

int Execute(const std::string &_command)
{
    FILE *const pipe = ::popen(_command.c_str(), "r");
    if( pipe == nullptr )
        return -1;
    char buffer[1024];
    while( std::fgets(buffer, sizeof buffer, pipe) != nullptr )
        ;
    const int status = ::pclose(pipe);
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

} // namespace

#undef PREFIX
