// Copyright (C) 2019-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "UnitTests_main.h"
#include <Base/algo.h>
#include <Base/dispatch_cpp.h>
#include <NativeFSManagerImpl.h>
#include <algorithm>
#include <sys/wait.h>
#include <filesystem>
#include <thread>

#define PREFIX "nc::utility::NativeFSManager "

namespace nc::utility {
bool VolumePathsMatch(std::string_view _a, std::string_view _b) noexcept;
}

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

    const NativeFSManagerImpl fsm;
    const auto info1 = fsm.VolumeFromFD(fd1);
    REQUIRE(info1 != nullptr);
    CHECK(info1->mounted_at_path == "/");

    const auto info2 = fsm.VolumeFromFD(fd2);
    REQUIRE(info2 != nullptr);
    CHECK(info2->mounted_at_path == "/System/Volumes/Data"); // this can be flaky (?)

    const auto info1_p = fsm.VolumeFromPath(p1);
    CHECK(info1_p == info1);

    const auto info2_p = fsm.VolumeFromPath(p2);
    CHECK(info2_p == info2);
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

TEST_CASE(PREFIX "VolumePathsMatch normalizes Unicode NFC/NFD, trailing slashes, and symlinks")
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

    // Symlinked prefix (/var -> /private/var), including combined symlink + NFC/NFD.
    CHECK(VolumePathsMatch("/var", "/private/var"));
    CHECK(VolumePathsMatch("/var/", "/private/var"));
    CHECK(VolumePathsMatch("/var/tmp/Caf\xc3\xa9", "/private/var/tmp/Cafe\xcc\x81"));

    const TempTestDir tmp_dir;
    const auto real_dir = tmp_dir.directory / "Caf\xc3\xa9";
    const auto link_dir = tmp_dir.directory / "cafe_link";
    std::filesystem::create_directory(real_dir);
    std::filesystem::create_directory_symlink(real_dir, link_dir);
    CHECK(VolumePathsMatch(link_dir.native(), (tmp_dir.directory / "Cafe\xcc\x81").native()));

    // Mismatched and empty paths must fail.
    CHECK_FALSE(VolumePathsMatch("/Volumes/ShareA", "/Volumes/ShareB"));
    CHECK_FALSE(VolumePathsMatch("/Volumes/Share", "/Volumes/Share2"));
    CHECK_FALSE(VolumePathsMatch("/", "/Volumes/Share"));
    CHECK_FALSE(VolumePathsMatch("", ""));
    CHECK_FALSE(VolumePathsMatch("", "/"));
    CHECK_FALSE(VolumePathsMatch("/Volumes/Share", ""));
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
