// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "Tests.h"
#include "TestEnv.h"
#include "../source/NativeBulkScan.h"
#include "../source/Copying/SourceItems.h"
#include "../include/Operations/Copying.h"
#include "../include/Operations/Compression.h"
#include "../source/Compression/ParallelZipWriter.h"
#include "../include/Operations/AttrsChanging.h"
#include "../include/Operations/Deletion.h"
#include "../source/Deletion/DeletionJob.h"
#include <Base/algo.h>
#include <Utility/PathManip.h>
#include <VFS/ArcLA.h>
#include <VFS/Native.h>
#include <algorithm>
#include <atomic>
#include <cerrno>
#include <condition_variable>
#include <fcntl.h>
#include <fmt/format.h>
#include <fstream>
#include <map>
#include <mutex>
#include <set>
#include <sys/acl.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <sys/xattr.h>
#include <spawn.h>
#include <thread>
#include <unistd.h>
#include <vector>

namespace NativeBulkScanAndOpsTests {

using namespace nc;
using namespace nc::ops;

#define PREFIX "nc::ops::NativeBulkScanAndOps "

namespace {

bool WriteBytes(const std::filesystem::path &_path, const std::vector<uint8_t> &_data)
{
    const int fd = ::open(_path.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if( fd < 0 )
        return false;
    const auto close_fd = at_scope_end([fd] { ::close(fd); });
    size_t offset = 0;
    while( offset < _data.size() ) {
        const ssize_t n = ::write(fd, _data.data() + offset, _data.size() - offset);
        if( n <= 0 )
            return false;
        offset += static_cast<size_t>(n);
    }
    return true;
}

std::vector<uint8_t> ReadBytes(const std::filesystem::path &_path)
{
    const int fd = ::open(_path.c_str(), O_RDONLY);
    if( fd < 0 )
        return {};
    const auto close_fd = at_scope_end([fd] { ::close(fd); });
    struct stat st{};
    if( ::fstat(fd, &st) != 0 || st.st_size <= 0 )
        return {};
    std::vector<uint8_t> out(static_cast<size_t>(st.st_size));
    size_t offset = 0;
    while( offset < out.size() ) {
        const ssize_t n = ::read(fd, out.data() + offset, out.size() - offset);
        if( n <= 0 )
            break;
        offset += static_cast<size_t>(n);
    }
    out.resize(offset);
    return out;
}

std::vector<VFSListingItem> FetchItems(const std::string &_dir, const std::vector<std::string> &_names, VFSHost &_host)
{
    return _host.FetchFlexibleListingItems(_dir, _names, 0).value_or(std::vector<VFSListingItem>{});
}

void AttachTestACL(int _fd)
{
    acl_t acl = acl_init(1);
    REQUIRE(acl != nullptr);
    const auto free_acl = at_scope_end([acl] { acl_free(acl); });
    acl_entry_t entry = nullptr;
    REQUIRE(acl_create_entry(&acl, &entry) == 0);
    REQUIRE(acl_set_tag_type(entry, ACL_EXTENDED_ALLOW) == 0);
    acl_permset_t perms = nullptr;
    REQUIRE(acl_get_permset(entry, &perms) == 0);
    REQUIRE(acl_add_perm(perms, ACL_READ_DATA) == 0);
    REQUIRE(acl_set_permset(entry, perms) == 0);
    uuid_t uuid{};
    REQUIRE(acl_set_qualifier(entry, uuid) == 0);
    REQUIRE(acl_set_fd_np(_fd, acl, ACL_TYPE_EXTENDED) == 0);
}

} // namespace

TEST_CASE(PREFIX "CanUseNativeBulkScan accepts concrete NativeHost and rejects mock subclasses")
{
    const auto native_host = TestEnv().vfs_native;
    CHECK(CanUseNativeBulkScan(*native_host));

    struct SubclassHost final : nc::vfs::NativeHost {
        using NativeHost::NativeHost;
    };
    const auto sub = std::make_shared<SubclassHost>(*TestEnv().native_fs_man, *TestEnv().fsevents_file_update);
    CHECK_FALSE(CanUseNativeBulkScan(*sub));
}

TEST_CASE(PREFIX "ReadNativeDirBulk returns accurate Basic and Full attributes and respects follow_symlinks")
{
    const TempTestDir tmp;
    const auto root = tmp.directory / "scan_root";
    const auto ext_dir = tmp.directory / "ext_dir";
    REQUIRE(::mkdir(root.c_str(), 0755) == 0);
    REQUIRE(::mkdir(ext_dir.c_str(), 0755) == 0);

    const std::vector<uint8_t> payload(1234, 0x5A);
    REQUIRE(WriteBytes(root / "file.bin", payload));
    REQUIRE(::chmod((root / "file.bin").c_str(), 0640) == 0);
    REQUIRE(::chflags((root / "file.bin").c_str(), UF_HIDDEN) == 0);
    REQUIRE(::mkdir((root / "subdir").c_str(), 0750) == 0);
    REQUIRE(::symlink((root / "file.bin").c_str(), (root / "link_to_file").c_str()) == 0);
    REQUIRE(::symlink(ext_dir.c_str(), (root / "link_to_dir").c_str()) == 0);
    REQUIRE(::symlink("/nonexistent/target/path", (root / "dangling_link").c_str()) == 0);

    std::vector<char> scratch;

    // 1. No-follow Full scan
    const auto nofollow = ReadNativeDirBulk(root.native(), BulkScanAttrs::Full, false, scratch, {});
    REQUIRE(nofollow.status == BulkScanStatus::Ok);
    REQUIRE(nofollow.entries.size() == 5);

    std::map<std::string, BulkScanEntry> by_name;
    for( const auto &e : nofollow.entries )
        by_name.emplace(e.name, e);

    REQUIRE(by_name.contains("file.bin"));
    CHECK(by_name["file.bin"].error == 0);
    CHECK(S_ISREG(by_name["file.bin"].stat.mode));
    CHECK((by_name["file.bin"].stat.mode & 0777) == 0640);
    CHECK(by_name["file.bin"].stat.size == 1234);
    CHECK((by_name["file.bin"].stat.flags & UF_HIDDEN) != 0);
    CHECK(by_name["file.bin"].stat.dev != 0);
    CHECK(by_name["file.bin"].stat.inode != 0);

    REQUIRE(by_name.contains("subdir"));
    CHECK(S_ISDIR(by_name["subdir"].stat.mode));
    CHECK((by_name["subdir"].stat.mode & 0777) == 0750);

    REQUIRE(by_name.contains("link_to_file"));
    CHECK(by_name["link_to_file"].error == 0);
    CHECK(S_ISLNK(by_name["link_to_file"].stat.mode));

    REQUIRE(by_name.contains("link_to_dir"));
    CHECK(by_name["link_to_dir"].error == 0);
    CHECK(S_ISLNK(by_name["link_to_dir"].stat.mode));

    REQUIRE(by_name.contains("dangling_link"));
    CHECK(by_name["dangling_link"].error == 0);
    CHECK(S_ISLNK(by_name["dangling_link"].stat.mode));

    // 2. Follow-symlinks Basic scan resolves valid symlinks and reports ENOENT only on dangling symlink
    const auto follow = ReadNativeDirBulk(root.native(), BulkScanAttrs::Basic, true, scratch, {});
    REQUIRE(follow.status == BulkScanStatus::Ok);
    std::map<std::string, BulkScanEntry> follow_map;
    for( const auto &e : follow.entries )
        follow_map.emplace(e.name, e);

    CHECK(follow_map["link_to_file"].error == 0);
    CHECK(S_ISREG(follow_map["link_to_file"].stat.mode));
    CHECK(follow_map["link_to_file"].stat.size == 1234);

    CHECK(follow_map["link_to_dir"].error == 0);
    CHECK(S_ISDIR(follow_map["link_to_dir"].stat.mode));

    CHECK(follow_map["dangling_link"].error == ENOENT);

    // 3. Cancellation stops immediately
    const auto cancelled = ReadNativeDirBulk(root.native(), BulkScanAttrs::Basic, false, scratch, [] { return true; });
    CHECK(cancelled.status == BulkScanStatus::Cancelled);
}

TEST_CASE(PREFIX "FStatNativeFDWithHints and LStatNativePathWithXAttrHint track xattr and ACL presence accurately")
{
    const TempTestDir tmp;
    const auto file_path = tmp.directory / "probe.dat";
    const std::vector<uint8_t> data(512, 0x33);
    REQUIRE(WriteBytes(file_path, data));

    const int fd = ::open(file_path.c_str(), O_RDONLY);
    REQUIRE(fd >= 0);
    const auto close_fd = at_scope_end([fd] { ::close(fd); });

    struct stat ref_st{};
    REQUIRE(::fstat(fd, &ref_st) == 0);

    NativeFDStatWithHints hints{};
    REQUIRE(FStatNativeFDWithHints(fd, hints) == 0);
    CHECK(hints.st.st_dev == ref_st.st_dev);
    CHECK(hints.st.st_ino == ref_st.st_ino);
    CHECK(hints.st.st_mode == ref_st.st_mode);
    CHECK(hints.st.st_uid == ref_st.st_uid);
    CHECK(hints.st.st_gid == ref_st.st_gid);
    CHECK(hints.st.st_size == ref_st.st_size);
    CHECK(hints.st.st_flags == ref_st.st_flags);
    CHECK(hints.known_no_acl == true);

    // Attach an xattr and confirm known_no_xattrs becomes false immediately on the live FD.
    const char val[] = "xattr-value";
    REQUIRE(::fsetxattr(fd, "com.nc.test.attr", val, sizeof(val) - 1, 0, 0) == 0);
    REQUIRE(FStatNativeFDWithHints(fd, hints) == 0);
    CHECK(hints.known_no_xattrs == false);
    CHECK(hints.known_no_acl == true);

    // Attach an ACL and confirm known_no_acl becomes false immediately on the live FD.
    AttachTestACL(fd);
    REQUIRE(FStatNativeFDWithHints(fd, hints) == 0);
    CHECK(hints.known_no_acl == false);

    // Directory path hint check (plain dir vs dir with xattr).
    const auto dir_path = tmp.directory / "dir_probe";
    REQUIRE(::mkdir(dir_path.c_str(), 0755) == 0);
    struct stat dir_st{};
    bool dir_no_xattrs = false;
    REQUIRE(LStatNativePathWithXAttrHint(dir_path.c_str(), dir_st, dir_no_xattrs) == 0);
    CHECK(S_ISDIR(dir_st.st_mode));
    REQUIRE(::setxattr(dir_path.c_str(), "com.nc.dir.attr", "ok", 2, 0, XATTR_NOFOLLOW) == 0);
    REQUIRE(LStatNativePathWithXAttrHint(dir_path.c_str(), dir_st, dir_no_xattrs) == 0);
    CHECK(dir_no_xattrs == false);
}

TEST_CASE(PREFIX
          "CopyingJob preserves xattrs, ACLs, dir perms/times/immutable, and double-buffered XXH3-128 verification")
{
    const TempTestDir tmp;
    const auto src_root = tmp.directory / "src";
    const auto dst_root = tmp.directory / "dst";
    REQUIRE(::mkdir(src_root.c_str(), 0755) == 0);
    REQUIRE(::mkdir(dst_root.c_str(), 0755) == 0);

    const auto tree = src_root / "tree";
    const auto sub = tree / "sub";
    REQUIRE(::mkdir(tree.c_str(), 0755) == 0);
    REQUIRE(::mkdir(sub.c_str(), 0755) == 0);

    // 9 MiB file (> 2 x 4 MiB buffer) exercises multi-swap double-buffered VerifyCopiedFile overlap.
    std::vector<uint8_t> big_payload(9uz * 1024 * 1024 + 137);
    for( size_t i = 0; i != big_payload.size(); ++i )
        big_payload[i] = static_cast<uint8_t>((i * 131 + 17) & 0xFF);
    const auto big_src = sub / "large.bin";
    REQUIRE(WriteBytes(big_src, big_payload));

    // Attach xattr + ACL to big_src and an xattr to sub directory.
    REQUIRE(::setxattr(big_src.c_str(), "com.nc.big", "payload", 7, 0, 0) == 0);
    {
        const int fd = ::open(big_src.c_str(), O_RDONLY);
        REQUIRE(fd >= 0);
        const auto close_fd = at_scope_end([fd] { ::close(fd); });
        AttachTestACL(fd);
    }
    REQUIRE(::setxattr(sub.c_str(), "com.nc.dir", "dirval", 6, 0, 0) == 0);

    // Plain file without xattr or ACL.
    const std::vector<uint8_t> plain_payload = {'p', 'l', 'a', 'i', 'n'};
    REQUIRE(WriteBytes(sub / "plain.txt", plain_payload));

    // Set past mtime, read-only permissions (0555), and UF_IMMUTABLE on sub directory.
    const timeval past_times[2] = {{.tv_sec = 1600000000, .tv_usec = 0}, {.tv_sec = 1600000000, .tv_usec = 0}};
    REQUIRE(::utimes(sub.c_str(), past_times) == 0);
    REQUIRE(::chmod(sub.c_str(), 0555) == 0);
    REQUIRE(::chflags(sub.c_str(), UF_IMMUTABLE) == 0);

    const auto unlock_cleanup = at_scope_end([&] {
        std::ignore = ::chflags(sub.c_str(), 0);
        std::ignore = ::chmod(sub.c_str(), 0755);
        std::ignore = ::chflags((dst_root / "tree" / "sub").c_str(), 0);
        std::ignore = ::chmod((dst_root / "tree" / "sub").c_str(), 0755);
    });

    CopyingOptions opts;
    opts.docopy = true;
    opts.verification = CopyingOptions::ChecksumVerification::Always;
    opts.copy_xattrs = true;
    opts.copy_file_times = true;
    opts.copy_unix_flags = true;
    opts.copy_unix_owners = true;

    const auto host = TestEnv().vfs_native;
    Copying op(FetchItems(src_root.native(), {"tree"}, *host), dst_root.native() + "/", host, opts);
    op.Start();
    op.Wait();
    REQUIRE(op.State() == OperationState::Completed);

    const auto dst_sub = dst_root / "tree" / "sub";
    const auto dst_big = dst_sub / "large.bin";
    const auto dst_plain = dst_sub / "plain.txt";

    // Exact multi-buffer payload verified.
    CHECK(ReadBytes(dst_big) == big_payload);
    CHECK(ReadBytes(dst_plain) == plain_payload);

    // Xattrs & ACL preserved on copied file and directory.
    char xbuf[32] = {};
    CHECK(::getxattr(dst_big.c_str(), "com.nc.big", xbuf, sizeof(xbuf), 0, 0) == 7);
    CHECK(std::string_view(xbuf, 7) == "payload");
    {
        const int dst_fd = ::open(dst_big.c_str(), O_RDONLY);
        REQUIRE(dst_fd >= 0);
        const auto close_fd = at_scope_end([dst_fd] { ::close(dst_fd); });
        acl_t copied_acl = acl_get_fd_np(dst_fd, ACL_TYPE_EXTENDED);
        CHECK(copied_acl != nullptr);
        if( copied_acl != nullptr )
            acl_free(copied_acl);
    }
    CHECK(::getxattr(dst_sub.c_str(), "com.nc.dir", xbuf, sizeof(xbuf), 0, 0) == 6);
    CHECK(std::string_view(xbuf, 6) == "dirval");

    // Merged directory metadata fixup preserved 0555 mode, past mtime, and UF_IMMUTABLE applied last.
    struct stat dst_sub_st{};
    REQUIRE(::lstat(dst_sub.c_str(), &dst_sub_st) == 0);
    CHECK((dst_sub_st.st_mode & 0777) == 0555);
    CHECK(dst_sub_st.st_mtimespec.tv_sec == 1600000000);
    CHECK((dst_sub_st.st_flags & UF_IMMUTABLE) != 0);
}

TEST_CASE(PREFIX "CopyingJob detects symlink loops during native bulk pre-scan when not preserving symlinks")
{
    const TempTestDir tmp;
    const auto src_root = tmp.directory / "src";
    const auto dst_root = tmp.directory / "dst";
    REQUIRE(::mkdir(src_root.c_str(), 0755) == 0);
    REQUIRE(::mkdir(dst_root.c_str(), 0755) == 0);
    REQUIRE(::mkdir((src_root / "dir").c_str(), 0755) == 0);
    REQUIRE(WriteBytes(src_root / "dir" / "a.txt", {'h', 'i'}));
    REQUIRE(::symlink("..", (src_root / "dir" / "loop").c_str()) == 0);

    bool saw_eloop = false;
    CopyingJobCallbacks hooks;
    hooks.m_OnCantAccessSourceItem = [&](Error _err, const std::string &, VFSHost &) {
        if( _err == Error{Error::POSIX, ELOOP} )
            saw_eloop = true;
        return CopyingJobCallbacks::CantAccessSourceItemResolution::Skip;
    };

    CopyingOptions opts;
    opts.docopy = true;
    opts.preserve_symlinks = false;

    const auto host = TestEnv().vfs_native;
    Copying op(FetchItems(src_root.native(), {"dir"}, *host), dst_root.native() + "/", host, opts);
    op.SetCallbackHooks(&hooks);
    op.Start();
    op.Wait();

    CHECK(saw_eloop);
    CHECK(op.State() == OperationState::Completed);
    CHECK(ReadBytes(dst_root / "dir" / "a.txt") == std::vector<uint8_t>{'h', 'i'});
}

TEST_CASE(
    PREFIX
    "CompressionJob bulk scan, reused archive_entry, open-FD stat, and directory EA skip preserve archive fidelity")
{
    const TempTestDir tmp;
    const auto src = tmp.directory / "src";
    const auto out = tmp.directory / "out";
    REQUIRE(::mkdir(src.c_str(), 0755) == 0);
    REQUIRE(::mkdir(out.c_str(), 0755) == 0);

    const auto folder = src / "pack";
    const auto plain_dir = folder / "plain_dir";
    const auto ea_dir = folder / "ea_dir";
    REQUIRE(::mkdir(folder.c_str(), 0755) == 0);
    REQUIRE(::mkdir(plain_dir.c_str(), 0755) == 0);
    REQUIRE(::mkdir(ea_dir.c_str(), 0755) == 0);

    const std::vector<uint8_t> f1_data = {'a', 'b', 'c', 'd'};
    const std::vector<uint8_t> f2_data(size_t{64} * 1024, 0x42);
    REQUIRE(WriteBytes(plain_dir / "plain.txt", f1_data));
    REQUIRE(WriteBytes(ea_dir / "with_ea.bin", f2_data));
    REQUIRE(::symlink("plain.txt", (plain_dir / "link.txt").c_str()) == 0);

    REQUIRE(::setxattr((ea_dir / "with_ea.bin").c_str(), "com.nc.fileea", "fval", 4, 0, 0) == 0);
    REQUIRE(::setxattr(ea_dir.c_str(), "com.nc.direa", "dval", 4, 0, 0) == 0);

    const auto host = TestEnv().vfs_native;
    Compression op(FetchItems(src.native(), {"pack"}, *host), out.native(), host);
    op.Start();
    op.Wait();
    REQUIRE(op.State() == OperationState::Completed);

    auto arc = std::make_shared<nc::vfs::ArchiveHost>(op.ArchivePath(), host);

    // Check plain file content and absence of spurious xattrs
    const auto plain_file = arc->CreateFile("/pack/plain_dir/plain.txt").value();
    REQUIRE(plain_file->Open(VFSFlags::OF_Read));
    CHECK(plain_file->ReadFile().value() == f1_data);
    CHECK(plain_file->XAttrCount() == 0);

    // Check symlink target
    CHECK(arc->ReadSymlink("/pack/plain_dir/link.txt").value() == "plain.txt");

    // Check file with xattr (read via open-FD OpenFDXAttrFile adapter)
    const auto ea_file = arc->CreateFile("/pack/ea_dir/with_ea.bin").value();
    REQUIRE(ea_file->Open(VFSFlags::OF_Read));
    CHECK(ea_file->ReadFile().value() == f2_data);
    CHECK(ea_file->XAttrCount() == 1);
    char buf[16] = {};
    REQUIRE(ea_file->XAttrGet("com.nc.fileea", buf, sizeof(buf)).value() == 4);
    CHECK(std::string_view(buf, 4) == "fval");

    // Check directory with xattr preserved and plain directory has 0 xattrs
    const auto arc_ea_dir = arc->CreateFile("/pack/ea_dir").value();
    REQUIRE(arc_ea_dir->Open(VFSFlags::OF_Read | VFSFlags::OF_Directory));
    CHECK(arc_ea_dir->XAttrCount() == 1);
    REQUIRE(arc_ea_dir->XAttrGet("com.nc.direa", buf, sizeof(buf)).value() == 4);
    CHECK(std::string_view(buf, 4) == "dval");

    const auto arc_plain_dir = arc->CreateFile("/pack/plain_dir").value();
    REQUIRE(arc_plain_dir->Open(VFSFlags::OF_Read | VFSFlags::OF_Directory));
    CHECK(arc_plain_dir->XAttrCount() == 0);
}

TEST_CASE(PREFIX "AttrsChangingJob bulk pre-scan updates recursive tree without following symlinks")
{
    const TempTestDir tmp;
    const auto tree = tmp.directory / "tree";
    const auto sub = tree / "sub";
    const auto ext = tmp.directory / "external";
    REQUIRE(::mkdir(tree.c_str(), 0755) == 0);
    REQUIRE(::mkdir(sub.c_str(), 0755) == 0);
    REQUIRE(::mkdir(ext.c_str(), 0755) == 0);
    REQUIRE(WriteBytes(sub / "inner.txt", {'x'}));
    REQUIRE(::chmod((sub / "inner.txt").c_str(), 0644) == 0);
    REQUIRE(WriteBytes(ext / "outside.txt", {'y'}));
    REQUIRE(::chmod((ext / "outside.txt").c_str(), 0644) == 0);
    REQUIRE(::symlink(ext.c_str(), (tree / "ext_link").c_str()) == 0);

    const auto host = TestEnv().vfs_native;
    AttrsChangingCommand cmd;
    cmd.items = FetchItems(tmp.directory.native(), {"tree"}, *host);
    cmd.permissions.emplace();
    cmd.permissions->oth_r = false;
    cmd.permissions->oth_x = false;
    cmd.flags.emplace();
    cmd.flags->u_hidden = true;
    cmd.apply_to_subdirs = true;

    AttrsChanging op{cmd};
    op.Start();
    op.Wait();
    REQUIRE(op.State() == OperationState::Completed);

    struct stat st{};
    REQUIRE(::lstat((sub / "inner.txt").c_str(), &st) == 0);
    CHECK((st.st_mode & 0777) == 0640);
    CHECK((st.st_flags & UF_HIDDEN) != 0);

    REQUIRE(::lstat((ext / "outside.txt").c_str(), &st) == 0);
    CHECK((st.st_mode & 0777) == 0644);
    CHECK((st.st_flags & UF_HIDDEN) == 0);
}

TEST_CASE(PREFIX "ReadNativeDirBulk re-stats mountpoints and firmlinks for accurate st_dev and inode")
{
    std::vector<char> scratch;
    const auto root_scan = ReadNativeDirBulk("/", BulkScanAttrs::Full, false, scratch, {});
    REQUIRE(root_scan.status == BulkScanStatus::Ok);

    struct stat root_st{};
    REQUIRE(::lstat("/", &root_st) == 0);

    std::map<std::string, BulkScanEntry> by_name;
    for( const auto &e : root_scan.entries )
        by_name.emplace(e.name, e);

    // /dev is always mounted as devfs (distinct st_dev from /).
    if( by_name.contains("dev") && by_name["dev"].error == 0 ) {
        struct stat dev_st{};
        REQUIRE(::lstat("/dev", &dev_st) == 0);
        CHECK(by_name["dev"].stat.dev == dev_st.st_dev);
        CHECK(by_name["dev"].stat.dev != root_st.st_dev);
        CHECK(by_name["dev"].stat.inode == dev_st.st_ino);
    }

    // /Users is a firmlink on modern macOS APFS volume groups; its inode/dev must match lstat("/Users").
    if( by_name.contains("Users") && by_name["Users"].error == 0 ) {
        struct stat users_st{};
        REQUIRE(::lstat("/Users", &users_st) == 0);
        CHECK(by_name["Users"].stat.dev == users_st.st_dev);
        CHECK(by_name["Users"].stat.inode == users_st.st_ino);
    }
}

TEST_CASE(PREFIX "FStatNativeFDWithHints accurately detects maximum-size 128-entry ACL")
{
    const TempTestDir tmp;
    const auto file_path = tmp.directory / "max_acl.dat";
    REQUIRE(WriteBytes(file_path, {'a', 'b', 'c'}));

    const int fd = ::open(file_path.c_str(), O_RDONLY);
    REQUIRE(fd >= 0);
    const auto close_fd = at_scope_end([fd] { ::close(fd); });

    acl_t acl = acl_init(ACL_MAX_ENTRIES);
    REQUIRE(acl != nullptr);
    const auto free_acl = at_scope_end([acl] { acl_free(acl); });
    for( int i = 0; i < ACL_MAX_ENTRIES; ++i ) {
        acl_entry_t entry = nullptr;
        REQUIRE(acl_create_entry(&acl, &entry) == 0);
        REQUIRE(acl_set_tag_type(entry, ACL_EXTENDED_ALLOW) == 0);
        acl_permset_t perms = nullptr;
        REQUIRE(acl_get_permset(entry, &perms) == 0);
        REQUIRE(acl_add_perm(perms, ACL_READ_DATA) == 0);
        REQUIRE(acl_set_permset(entry, perms) == 0);
        uuid_t uuid{};
        uuid[0] = static_cast<unsigned char>(i + 1);
        REQUIRE(acl_set_qualifier(entry, uuid) == 0);
    }
    REQUIRE(acl_set_fd_np(fd, acl, ACL_TYPE_EXTENDED) == 0);

    NativeFDStatWithHints hints{};
    REQUIRE(FStatNativeFDWithHints(fd, hints) == 0);
    CHECK(hints.known_no_acl == false);
}

TEST_CASE(PREFIX "CopyingJob does not cache VolumeInfo by colliding APFS Volume Group dev_t")
{
    const TempTestDir tmp;
    const auto src_dir = tmp.directory / "vol_a";
    const auto dst_dir = tmp.directory / "vol_b";
    REQUIRE(::mkdir(src_dir.c_str(), 0755) == 0);
    REQUIRE(::mkdir(dst_dir.c_str(), 0755) == 0);

    const std::vector<uint8_t> payload(4096, 0x7E);
    const auto src_file = src_dir / "moved.bin";
    REQUIRE(WriteBytes(src_file, payload));

    struct stat src_st{};
    REQUIRE(::lstat(src_file.c_str(), &src_st) == 0);
    const dev_t shared_dev = src_st.st_dev;

    // Two distinct volumes sharing the exact same dev_id (mimicking "/" and "/System/Volumes/Data").
    auto vol_a = std::make_shared<nc::utility::NativeFileSystemInfo>();
    vol_a->mounted_at_path = src_dir.native() + "/";
    vol_a->fs_type_name = "apfs";
    vol_a->basic.dev_id = shared_dev;
    vol_a->basic.fs_id = {{101, 1}};
    vol_a->basic.block_size = 4096;
    vol_a->basic.io_size = 4096;
    vol_a->mount_flags.local = true;

    auto vol_b = std::make_shared<nc::utility::NativeFileSystemInfo>();
    vol_b->mounted_at_path = dst_dir.native() + "/";
    vol_b->fs_type_name = "apfs";
    vol_b->basic.dev_id = shared_dev;
    vol_b->basic.fs_id = {{202, 2}};
    vol_b->basic.block_size = 4096;
    vol_b->basic.io_size = 4096;
    vol_b->mount_flags.local = true;

    class CollidingDevFSManager final : public nc::utility::NativeFSManager
    {
    public:
        Info a;
        Info b;
        std::string a_prefix;
        std::string b_prefix;

        std::vector<Info> Volumes() const override { return {a, b}; }
        Info VolumeFromFD(const int _fd) const noexcept override
        {
            char path_buf[PATH_MAX] = {};
            if( ::fcntl(_fd, F_GETPATH, path_buf) == 0 )
                return VolumeFromPath(path_buf);
            return nullptr;
        }
        Info VolumeFromPath(const std::string_view _path) const noexcept override
        {
            if( _path == b_prefix || _path.starts_with(b->mounted_at_path) )
                return b;
            if( _path == a_prefix || _path.starts_with(a->mounted_at_path) )
                return a;
            return nullptr;
        }
        Info VolumeFromPathFast(const std::string_view _path) const noexcept override { return VolumeFromPath(_path); }
        Info VolumeFromMountPoint(const std::string_view _mp) const noexcept override { return VolumeFromPath(_mp); }
        void UpdateSpaceInformation(const Info &) override {}
        void EjectVolumeContainingPath(const std::string &) override {}
        bool IsVolumeContainingPathEjectable(const std::string &) override { return false; }
    };

    CollidingDevFSManager fs_mgr;
    fs_mgr.a = vol_a;
    fs_mgr.b = vol_b;
    fs_mgr.a_prefix = src_dir.native();
    fs_mgr.b_prefix = dst_dir.native();

    const auto host = std::make_shared<nc::vfs::NativeHost>(fs_mgr, *TestEnv().fsevents_file_update);
    CopyingOptions opts;
    opts.docopy = false; // Move!

    Copying op(FetchItems(src_dir.native(), {"moved.bin"}, *host), dst_dir.native() + "/", host, opts);
    op.Start();
    op.Wait();
    REQUIRE(op.State() == OperationState::Completed);

    // Must have executed a cross-volume copy+delete (new inode, not an in-place same-volume rename).
    CHECK_FALSE(std::filesystem::exists(src_file));
    const auto dst_file = dst_dir / "moved.bin";
    REQUIRE(std::filesystem::exists(dst_file));
    struct stat dst_st{};
    REQUIRE(::lstat(dst_file.c_str(), &dst_st) == 0);
    CHECK(dst_st.st_ino != src_st.st_ino);
    CHECK(ReadBytes(dst_file) == payload);
}

TEST_CASE(PREFIX "CopyingJob clears stale destination directory flags when merging from flag-free source")
{
    const TempTestDir tmp;
    const auto src_root = tmp.directory / "src";
    const auto dst_root = tmp.directory / "dst";
    REQUIRE(::mkdir(src_root.c_str(), 0755) == 0);
    REQUIRE(::mkdir(dst_root.c_str(), 0755) == 0);

    const auto src_dir = src_root / "merged";
    const auto dst_dir = dst_root / "merged";
    REQUIRE(::mkdir(src_dir.c_str(), 0755) == 0);
    REQUIRE(::mkdir(dst_dir.c_str(), 0755) == 0);
    REQUIRE(::chflags(dst_dir.c_str(), UF_HIDDEN) == 0);
    REQUIRE(WriteBytes(src_dir / "f.txt", {'o', 'k'}));

    CopyingOptions opts;
    opts.docopy = true;
    opts.copy_unix_flags = true;

    const auto host = TestEnv().vfs_native;
    Copying op(FetchItems(src_root.native(), {"merged"}, *host), dst_root.native() + "/", host, opts);
    op.Start();
    op.Wait();
    REQUIRE(op.State() == OperationState::Completed);

    struct stat dst_st{};
    REQUIRE(::lstat(dst_dir.c_str(), &dst_st) == 0);
    CHECK((dst_st.st_flags & UF_HIDDEN) == 0);
}

TEST_CASE(PREFIX "DeletionJob bulk scan and parallel leaf unlink removes 200+ file tree without touching symlink "
                 "targets")
{
    const TempTestDir tmp;
    const auto host = TestEnv().vfs_native;

    const auto ext_dir = tmp.directory / "external_target";
    const auto ext_nested = ext_dir / "nested";
    REQUIRE(::mkdir(ext_dir.c_str(), 0755) == 0);
    REQUIRE(::mkdir(ext_nested.c_str(), 0755) == 0);
    const std::vector<uint8_t> keep_payload = {'s', 'a', 'f', 'e', '!'};
    REQUIRE(WriteBytes(ext_dir / "keep.txt", keep_payload));
    REQUIRE(WriteBytes(ext_nested / "keep2.txt", {'o', 'k'}));

    const auto target = tmp.directory / "delete_tree";
    const auto sub_big = target / "sub_big"; // > 512 files to exercise multi-batch chunking
    const auto sub_deep = sub_big / "deep";
    const auto sub_small = target / "sub_small"; // < 8 files to exercise below-threshold serial fallback
    const auto sub_empty = sub_small / "empty";
    REQUIRE(::mkdir(target.c_str(), 0755) == 0);
    REQUIRE(::mkdir(sub_big.c_str(), 0755) == 0);
    REQUIRE(::mkdir(sub_deep.c_str(), 0755) == 0);
    REQUIRE(::mkdir(sub_small.c_str(), 0755) == 0);
    REQUIRE(::mkdir(sub_empty.c_str(), 0755) == 0);

    for( int i = 0; i < 40; ++i )
        REQUIRE(WriteBytes(target / fmt::format("root_{:03d}.dat", i), {'r'}));
    for( int i = 0; i < 540; ++i )
        REQUIRE(WriteBytes(sub_big / fmt::format("a_{:03d}.dat", i), {'a'}));
    for( int i = 0; i < 30; ++i )
        REQUIRE(WriteBytes(sub_deep / fmt::format("d_{:03d}.dat", i), {'d'}));
    for( int i = 0; i < 5; ++i )
        REQUIRE(WriteBytes(sub_small / fmt::format("s_{:03d}.dat", i), {'s'}));
    // Standalone AppleDouble-named file without an origin file must still be deleted.
    REQUIRE(WriteBytes(sub_small / "._orphan.dat", {'o'}));

    // Symlinks pointing to external directory and a dangling target must be unlinked as leaves only.
    REQUIRE(::symlink(ext_dir.c_str(), (target / "link_to_ext").c_str()) == 0);
    REQUIRE(::symlink(ext_dir.c_str(), (sub_big / "nested_link_to_ext").c_str()) == 0);
    REQUIRE(::symlink("/nonexistent/nc_deletion_target", (sub_deep / "dangling_link").c_str()) == 0);

    Deletion op{FetchItems(tmp.directory.native(), {"delete_tree"}, *host), DeletionType::Permanent};
    op.Start();
    op.Wait();

    REQUIRE(op.State() == OperationState::Completed);
    CHECK_FALSE(std::filesystem::exists(target));
    // 5 dirs + (40 + 540 + 30 + 5 + 1) files + 3 symlinks = 624 items
    CHECK(op.Statistics().VolumeTotal(Statistics::SourceType::Items) == 624);
    CHECK(op.Statistics().VolumeProcessed(Statistics::SourceType::Items) == 624);

    // External symlink target directory and all its contents MUST remain 100% intact.
    REQUIRE(std::filesystem::exists(ext_dir));
    CHECK(ReadBytes(ext_dir / "keep.txt") == keep_payload);
    CHECK(ReadBytes(ext_nested / "keep2.txt") == std::vector<uint8_t>{'o', 'k'});
}

TEST_CASE(PREFIX "DeletionJob parallel leaf unlink invalidates NativeHost directory cache and falls back cleanly on "
                 "symlinked parent directory")
{
    const TempTestDir tmp;
    const auto host = TestEnv().vfs_native;

    // 1. Directory cache coherence after parallel batch unlink of top-level selected files.
    const auto cached_dir = tmp.directory / "cached_dir";
    REQUIRE(::mkdir(cached_dir.c_str(), 0755) == 0);
    std::vector<std::string> to_delete;
    for( int i = 0; i < 20; ++i ) {
        const auto name = fmt::format("item_{:02d}.txt", i);
        REQUIRE(WriteBytes(cached_dir / name, {'x'}));
        if( i < 12 )
            to_delete.push_back(name);
    }

    host->SetDirectoryCacheMinEntries(1);
    const auto restore_cache = at_scope_end([&] {
        host->SetDirectoryCacheMinEntries(10'000);
        host->ClearDirectoryCache();
    });

    const auto before = host->FetchDirectoryListing(cached_dir.native(), VFSFlags::F_NoDotDot);
    REQUIRE(before.has_value());
    REQUIRE((*before)->Count() == 20);

    Deletion op{FetchItems(cached_dir.native(), to_delete, *host), DeletionType::Permanent};
    op.Start();
    op.Wait();
    REQUIRE(op.State() == OperationState::Completed);

    const auto after = host->FetchDirectoryListing(cached_dir.native(), VFSFlags::F_NoDotDot);
    REQUIRE(after.has_value());
    CHECK((*after)->Count() == 8);

    // 2. Top-level multi-file deletion inside a symlinked parent directory (O_NOFOLLOW -> ELOOP fallback).
    const auto real_parent = tmp.directory / "real_parent";
    const auto link_parent = tmp.directory / "link_parent";
    REQUIRE(::mkdir(real_parent.c_str(), 0755) == 0);
    REQUIRE(::symlink(real_parent.c_str(), link_parent.c_str()) == 0);
    std::vector<std::string> sym_files;
    for( int i = 0; i < 16; ++i ) {
        const auto name = fmt::format("f_{:02d}.dat", i);
        REQUIRE(WriteBytes(real_parent / name, {'y'}));
        sym_files.push_back(name);
    }

    Deletion sym_op{FetchItems(link_parent.native(), sym_files, *host), DeletionType::Permanent};
    sym_op.Start();
    sym_op.Wait();
    REQUIRE(sym_op.State() == OperationState::Completed);
    for( const auto &name : sym_files )
        CHECK_FALSE(std::filesystem::exists(real_parent / name));
    CHECK(std::filesystem::is_symlink(link_parent));
}

TEST_CASE(PREFIX "DeletionJob parallel leaf batch routes locked UF_IMMUTABLE items serially to callback")
{
    const TempTestDir tmp;
    const auto host = TestEnv().vfs_native;
    const auto target = tmp.directory / "locked_batch";
    REQUIRE(::mkdir(target.c_str(), 0755) == 0);

    const std::set<int> locked_indices = {3, 14, 27};
    for( int i = 0; i < 30; ++i ) {
        const auto p = target / fmt::format("f_{:02d}.dat", i);
        REQUIRE(WriteBytes(p, {'z'}));
        if( locked_indices.contains(i) )
            REQUIRE(::chflags(p.c_str(), UF_IMMUTABLE) == 0);
    }
    const auto locked_link = target / "locked_link";
    REQUIRE(::symlink("/bin/sh", locked_link.c_str()) == 0);
    REQUIRE(::lchflags(locked_link.c_str(), UF_IMMUTABLE) == 0);

    const auto unlock_cleanup = at_scope_end([&] {
        for( const int i : locked_indices )
            std::ignore = ::chflags((target / fmt::format("f_{:02d}.dat", i)).c_str(), 0);
        std::ignore = ::lchflags(locked_link.c_str(), 0);
    });

    auto run_job = [](DeletionJob &_job) {
        std::mutex m;
        std::condition_variable cv;
        bool finished = false;
        _job.SetFinishCallback([&] {
            {
                const std::lock_guard lock{m};
                finished = true;
            }
            cv.notify_all();
        });
        _job.Run();
        std::unique_lock lock{m};
        cv.wait(lock, [&] { return finished; });
    };

    SECTION("Skip keeps locked items and parent directory intact while removing unlocked leaves")
    {
        DeletionJob job{FetchItems(tmp.directory.native(), {"locked_batch"}, *host), DeletionType::Permanent};
        std::atomic<int> active_callbacks{0};
        bool overlapped = false;
        bool all_eperm = true;
        bool all_permanent = true;
        bool all_had_pending_items = true;
        bool rmdir_was_enotempty = false;
        std::set<std::thread::id> callback_threads;
        std::set<std::string> locked_seen;
        int rmdir_errors = 0;

        job.m_OnLockedItem = [&](Error _err, const std::string &_path, VFSHost &, DeletionType _type) {
            if( active_callbacks.fetch_add(1, std::memory_order_acq_rel) != 0 )
                overlapped = true;
            all_eperm = all_eperm && (_err == Error{Error::POSIX, EPERM});
            all_permanent = all_permanent && (_type == DeletionType::Permanent);
            // parent dir (and any subsequent locked items) must still be counted in ItemsInScript()
            all_had_pending_items = all_had_pending_items && (job.ItemsInScript() > 0);
            callback_threads.insert(std::this_thread::get_id());
            locked_seen.insert(_path);
            active_callbacks.fetch_sub(1, std::memory_order_acq_rel);
            return DeletionJobCallbacks::LockedItemResolution::Skip;
        };
        job.m_OnRmdirError = [&](Error _err, const std::string &, VFSHost &) {
            rmdir_was_enotempty = (_err == Error{Error::POSIX, ENOTEMPTY});
            ++rmdir_errors;
            return DeletionJobCallbacks::RmdirErrorResolution::Skip;
        };

        run_job(job);

        CHECK(job.IsCompleted());
        CHECK_FALSE(overlapped);
        CHECK(all_eperm);
        CHECK(all_permanent);
        CHECK(all_had_pending_items);
        CHECK(callback_threads.size() == 1);
        CHECK(locked_seen.size() == 4);
        CHECK(rmdir_errors == 1);
        CHECK(rmdir_was_enotempty);

        // Unlocked files removed; locked files, locked symlink, and parent dir remain intact.
        CHECK(std::filesystem::exists(target));
        for( int i = 0; i < 30; ++i ) {
            const auto p = target / fmt::format("f_{:02d}.dat", i);
            if( locked_indices.contains(i) )
                CHECK(std::filesystem::exists(p));
            else
                CHECK_FALSE(std::filesystem::exists(p));
        }
        CHECK(std::filesystem::is_symlink(locked_link));
    }

    SECTION("Unlock clears UF_IMMUTABLE serially and deletes all items and parent directory")
    {
        DeletionJob job{FetchItems(tmp.directory.native(), {"locked_batch"}, *host), DeletionType::Permanent};
        std::atomic<int> active_callbacks{0};
        bool overlapped = false;
        bool all_eperm = true;
        bool all_permanent = true;
        std::set<std::thread::id> callback_threads;
        size_t locked_calls = 0;

        job.m_OnLockedItem = [&](Error _err, const std::string &, VFSHost &, DeletionType _type) {
            if( active_callbacks.fetch_add(1, std::memory_order_acq_rel) != 0 )
                overlapped = true;
            all_eperm = all_eperm && (_err == Error{Error::POSIX, EPERM});
            all_permanent = all_permanent && (_type == DeletionType::Permanent);
            callback_threads.insert(std::this_thread::get_id());
            ++locked_calls;
            active_callbacks.fetch_sub(1, std::memory_order_acq_rel);
            return DeletionJobCallbacks::LockedItemResolution::Unlock;
        };

        run_job(job);

        CHECK(job.IsCompleted());
        CHECK_FALSE(overlapped);
        CHECK(all_eperm);
        CHECK(all_permanent);
        CHECK(callback_threads.size() == 1);
        CHECK(locked_calls == 4);
        CHECK_FALSE(std::filesystem::exists(target));
        CHECK(job.Statistics().VolumeProcessed(Statistics::SourceType::Items) == 32);
    }

    SECTION("Deletion operation with UnlockAll removes locked batch cleanly")
    {
        DeletionOptions opts;
        opts.type = DeletionType::Permanent;
        opts.locked_items_behaviour = DeletionOptions::LockedItemBehavior::UnlockAll;
        Deletion op{FetchItems(tmp.directory.native(), {"locked_batch"}, *host), opts};
        op.Start();
        op.Wait();
        REQUIRE(op.State() == OperationState::Completed);
        CHECK_FALSE(std::filesystem::exists(target));
    }
}

TEST_CASE(PREFIX "DeletionJob handles mid-batch Stop, ReadDir AccessError retry, and Trash mode")
{
    const TempTestDir tmp;
    const auto host = TestEnv().vfs_native;

    auto run_job = [](DeletionJob &_job) {
        std::mutex m;
        std::condition_variable cv;
        bool finished = false;
        _job.SetFinishCallback([&] {
            {
                const std::lock_guard lock{m};
                finished = true;
            }
            cv.notify_all();
        });
        _job.Run();
        std::unique_lock lock{m};
        cv.wait(lock, [&] { return finished; });
    };

    SECTION("Mid-batch Stop halts immediately without invoking further callbacks or rmdir")
    {
        const auto target = tmp.directory / "stop_batch";
        REQUIRE(::mkdir(target.c_str(), 0755) == 0);
        const std::set<int> locked_indices = {5, 15, 25};
        for( int i = 0; i < 40; ++i ) {
            const auto p = target / fmt::format("s_{:02d}.dat", i);
            REQUIRE(WriteBytes(p, {'q'}));
            if( locked_indices.contains(i) )
                REQUIRE(::chflags(p.c_str(), UF_IMMUTABLE) == 0);
        }
        const auto unlock_cleanup = at_scope_end([&] {
            for( const int i : locked_indices )
                std::ignore = ::chflags((target / fmt::format("s_{:02d}.dat", i)).c_str(), 0);
        });

        DeletionJob job{FetchItems(tmp.directory.native(), {"stop_batch"}, *host), DeletionType::Permanent};
        int locked_calls = 0;
        int rmdir_calls = 0;
        job.m_OnLockedItem = [&](Error, const std::string &, VFSHost &, DeletionType) {
            ++locked_calls;
            return DeletionJobCallbacks::LockedItemResolution::Stop;
        };
        job.m_OnRmdirError = [&](Error, const std::string &, VFSHost &) {
            ++rmdir_calls;
            return DeletionJobCallbacks::RmdirErrorResolution::Skip;
        };

        run_job(job);

        CHECK(job.IsStopped());
        CHECK(locked_calls == 1);
        CHECK(rmdir_calls == 0);
        CHECK(std::filesystem::exists(target));
        for( const int i : locked_indices )
            CHECK(std::filesystem::exists(target / fmt::format("s_{:02d}.dat", i)));
    }

    SECTION("Bulk ReadDir AccessError routes through m_OnReadDirError and recovers on Retry")
    {
        const auto target = tmp.directory / "perm_tree";
        const auto sub = target / "unreadable";
        REQUIRE(::mkdir(target.c_str(), 0755) == 0);
        REQUIRE(::mkdir(sub.c_str(), 0755) == 0);
        for( int i = 0; i < 12; ++i )
            REQUIRE(WriteBytes(sub / fmt::format("u_{:02d}.dat", i), {'u'}));
        REQUIRE(::chmod(sub.c_str(), 0000) == 0);
        const auto restore_mode = at_scope_end([&] { std::ignore = ::chmod(sub.c_str(), 0755); });

        DeletionJob job{FetchItems(tmp.directory.native(), {"perm_tree"}, *host), DeletionType::Permanent};
        int read_errors = 0;
        std::optional<Error> observed_err;
        std::string observed_path;
        job.m_OnReadDirError = [&](Error _err, const std::string &_path, VFSHost &) {
            ++read_errors;
            observed_err = _err;
            observed_path = _path;
            std::ignore = ::chmod(sub.c_str(), 0755);
            return DeletionJobCallbacks::ReadDirErrorResolution::Retry;
        };

        run_job(job);

        CHECK(job.IsCompleted());
        CHECK(read_errors == 1);
        CHECK(observed_err == Error{Error::POSIX, EACCES});
        CHECK(observed_path == sub.native());
        CHECK_FALSE(std::filesystem::exists(target));
    }

    SECTION("Trash mode on concrete NativeHost never bulk-scans or parallel-unlinks children")
    {
        const auto ext_dir = tmp.directory / "trash_ext";
        REQUIRE(::mkdir(ext_dir.c_str(), 0755) == 0);
        REQUIRE(WriteBytes(ext_dir / "keep.txt", {'t', 'r'}));

        const auto target = tmp.directory / "trash_locked_tree";
        REQUIRE(::mkdir(target.c_str(), 0755) == 0);
        for( int i = 0; i < 20; ++i )
            REQUIRE(WriteBytes(target / fmt::format("t_{:02d}.dat", i), {'t'}));
        REQUIRE(::symlink(ext_dir.c_str(), (target / "ext_link").c_str()) == 0);
        REQUIRE(::chflags(target.c_str(), UF_IMMUTABLE) == 0);
        const auto unlock_target = at_scope_end([&] { std::ignore = ::chflags(target.c_str(), 0); });

        DeletionJob job{FetchItems(tmp.directory.native(), {"trash_locked_tree"}, *host), DeletionType::Trash};
        int locked_calls = 0;
        DeletionType observed_type = DeletionType::Permanent;
        job.m_OnLockedItem = [&](Error, const std::string &, VFSHost &, DeletionType _type) {
            ++locked_calls;
            observed_type = _type;
            return DeletionJobCallbacks::LockedItemResolution::Skip;
        };

        run_job(job);

        CHECK(job.IsCompleted());
        CHECK(locked_calls == 1);
        CHECK(observed_type == DeletionType::Trash);
        // Only the top-level directory was queued; children were never scanned or unlinked.
        CHECK(job.Statistics().VolumeTotal(Statistics::SourceType::Items) == 0); // 1 estimated - 1 skipped
        for( int i = 0; i < 20; ++i )
            CHECK(std::filesystem::exists(target / fmt::format("t_{:02d}.dat", i)));
        CHECK(std::filesystem::is_symlink(target / "ext_link"));
        CHECK(ReadBytes(ext_dir / "keep.txt") == std::vector<uint8_t>{'t', 'r'});
    }

    SECTION("Trash deletion invokes Trash without Unlink, RmDir, or directory scan and preserves symlink targets")
    {
        const auto fake_trash = tmp.directory / "fake_trash";
        const auto ext_dir = tmp.directory / "spy_trash_ext";
        const auto target = tmp.directory / "spy_trash_tree";
        REQUIRE(::mkdir(fake_trash.c_str(), 0755) == 0);
        REQUIRE(::mkdir(ext_dir.c_str(), 0755) == 0);
        REQUIRE(WriteBytes(ext_dir / "keep.txt", {'s', 'p'}));
        REQUIRE(::mkdir(target.c_str(), 0755) == 0);
        for( int i = 0; i < 20; ++i )
            REQUIRE(WriteBytes(target / fmt::format("f_{:02d}.dat", i), {'f'}));
        REQUIRE(::symlink(ext_dir.c_str(), (target / "ext_link").c_str()) == 0);

        struct TrashSpyHost final : nc::vfs::NativeHost {
            using NativeHost::NativeHost;
            std::filesystem::path trash_root;
            std::atomic<int> trash_calls{0};
            std::atomic<int> unlink_calls{0};
            std::atomic<int> rmdir_calls{0};
            std::atomic<int> list_calls{0};

            std::expected<void, nc::Error> Trash(std::string_view _path, const VFSCancelChecker &) override
            {
                ++trash_calls;
                const std::filesystem::path src{EnsureNoTrailingSlash(std::string{_path})};
                std::error_code ec;
                std::filesystem::rename(src, trash_root / src.filename(), ec);
                if( ec )
                    return std::unexpected(nc::Error{nc::Error::POSIX, ec.value()});
                return {};
            }
            std::expected<void, Error> Unlink(std::string_view _path, const VFSCancelChecker &_c) override
            {
                ++unlink_calls;
                return NativeHost::Unlink(_path, _c);
            }
            std::expected<void, Error> RemoveDirectory(std::string_view _path, const VFSCancelChecker &_c) override
            {
                ++rmdir_calls;
                return NativeHost::RemoveDirectory(_path, _c);
            }
            std::expected<void, Error>
            IterateDirectoryListing(std::string_view _path,
                                    const std::function<bool(const VFSDirEnt &_dirent)> &_h) override
            {
                ++list_calls;
                return NativeHost::IterateDirectoryListing(_path, _h);
            }
        };

        const auto spy = std::make_shared<TrashSpyHost>(*TestEnv().native_fs_man, *TestEnv().fsevents_file_update);
        spy->trash_root = fake_trash;

        Deletion op{FetchItems(tmp.directory.native(), {"spy_trash_tree"}, *spy), DeletionType::Trash};
        op.Start();
        op.Wait();

        REQUIRE(op.State() == OperationState::Completed);
        CHECK(spy->trash_calls == 1);
        CHECK(spy->unlink_calls == 0);
        CHECK(spy->rmdir_calls == 0);
        CHECK(spy->list_calls == 0);
        CHECK_FALSE(std::filesystem::exists(target));
        CHECK(std::filesystem::exists(fake_trash / "spy_trash_tree"));
        CHECK(ReadBytes(ext_dir / "keep.txt") == std::vector<uint8_t>{'s', 'p'});
    }
}

TEST_CASE(PREFIX "CopyingJob XXH3-128 verification detects single-bit corruption and preserves source on move")
{
    struct CorruptingReadbackFile final : VFSFile {
        CorruptingReadbackFile(std::string_view _path,
                               const VFSHostPtr &_host,
                               std::shared_ptr<VFSFile> _inner,
                               bool _corrupt_reads,
                               uint64_t _flip_offset)
            : VFSFile(_path, _host), m_Inner(std::move(_inner)), m_CorruptReads(_corrupt_reads),
              m_FlipOffset(_flip_offset)
        {
        }
        std::expected<void, Error> Open(unsigned long _open_flags, const VFSCancelChecker &_cancel) override
        {
            m_OpenedReadOnly = ((_open_flags & VFSFlags::OF_Read) != 0 && (_open_flags & VFSFlags::OF_Write) == 0);
            m_Offset = 0;
            return m_Inner->Open(_open_flags, _cancel);
        }
        bool IsOpened() const override { return m_Inner->IsOpened(); }
        std::expected<void, Error> Close() override { return m_Inner->Close(); }
        ReadParadigm GetReadParadigm() const override { return m_Inner->GetReadParadigm(); }
        WriteParadigm GetWriteParadigm() const override { return m_Inner->GetWriteParadigm(); }
        std::expected<size_t, Error> Read(void *_buf, size_t _size) override
        {
            auto rc = m_Inner->Read(_buf, _size);
            if( rc && *rc > 0 ) {
                const uint64_t start = m_Offset;
                const uint64_t end = start + *rc;
                if( m_CorruptReads && m_OpenedReadOnly && m_FlipOffset >= start && m_FlipOffset < end )
                    static_cast<uint8_t *>(_buf)[m_FlipOffset - start] ^= 0x01;
                m_Offset = end;
            }
            return rc;
        }
        std::expected<size_t, Error> Write(const void *_buf, size_t _size) override
        {
            return m_Inner->Write(_buf, _size);
        }
        std::expected<uint64_t, Error> Size() const override { return m_Inner->Size(); }
        std::expected<uint64_t, Error> Pos() const override { return m_Inner->Pos(); }
        std::expected<uint64_t, Error> Seek(off_t _off, int _basis) override { return m_Inner->Seek(_off, _basis); }
        bool Eof() const override { return m_Inner->Eof(); }

    private:
        std::shared_ptr<VFSFile> m_Inner;
        bool m_CorruptReads = false;
        bool m_OpenedReadOnly = false;
        uint64_t m_FlipOffset = 0;
        uint64_t m_Offset = 0;
    };

    struct CorruptingReadbackHost final : nc::vfs::NativeHost {
        using NativeHost::NativeHost;
        bool corrupt_reads = false;
        uint64_t flip_offset = 0;

        bool IsNativeFS() const noexcept override { return false; }
        std::expected<std::shared_ptr<VFSFile>, Error> CreateFile(std::string_view _path,
                                                                  const VFSCancelChecker &_cancel) override
        {
            auto inner = NativeHost::CreateFile(_path, _cancel);
            if( !inner )
                return inner;
            return std::make_shared<CorruptingReadbackFile>(
                _path, SharedPtr(), std::move(*inner), corrupt_reads, flip_offset);
        }
    };

    const TempTestDir tmp;
    const auto src_dir = tmp.directory / "src";
    const auto dst_dir = tmp.directory / "dst";
    REQUIRE(::mkdir(src_dir.c_str(), 0755) == 0);
    REQUIRE(::mkdir(dst_dir.c_str(), 0755) == 0);

    // > 4 MiB payload exercises multi-buffer read/write and overlapped VerifyCopiedFile.
    constexpr size_t kPayloadSize = 5uz * 1024 * 1024 + 137;
    constexpr uint64_t kFlipOffset = 4uz * 1024 * 1024 + 73;
    std::vector<uint8_t> payload(kPayloadSize);
    for( size_t i = 0; i != payload.size(); ++i )
        payload[i] = static_cast<uint8_t>((i * 131 + 17) & 0xFF);

    const auto src_file = src_dir / "payload.bin";
    REQUIRE(WriteBytes(src_file, payload));

    const auto dst_host =
        std::make_shared<CorruptingReadbackHost>(*TestEnv().native_fs_man, *TestEnv().fsevents_file_update);
    dst_host->flip_offset = kFlipOffset;

    SECTION("single-bit flip in second 4 MiB chunk halts move and keeps source intact")
    {
        dst_host->corrupt_reads = true;

        std::vector<std::string> failed_paths;
        nc::ops::CopyingJobCallbacks hooks;
        hooks.m_OnFileVerificationFailed = [&](const std::string &_path, VFSHost &) { failed_paths.push_back(_path); };

        CopyingOptions opts;
        opts.docopy = false;
        opts.verification = CopyingOptions::ChecksumVerification::WhenMoves;

        Copying op(FetchItems(src_dir.native(), {"payload.bin"}, *TestEnv().vfs_native),
                   dst_dir.native() + "/",
                   dst_host,
                   opts);
        op.SetCallbackHooks(&hooks);
        op.Start();
        op.Wait();

        CHECK(op.State() == OperationState::Stopped);
        REQUIRE(failed_paths.size() == 1);
        CHECK(failed_paths.front() == (dst_dir / "payload.bin").native());
        REQUIRE(std::filesystem::exists(src_file));
        CHECK(ReadBytes(src_file) == payload);
    }

    SECTION("uncorrupted multi-chunk move completes and verifies cleanly")
    {
        dst_host->corrupt_reads = false;

        int verify_failures = 0;
        nc::ops::CopyingJobCallbacks hooks;
        hooks.m_OnFileVerificationFailed = [&](const std::string &, VFSHost &) { ++verify_failures; };

        CopyingOptions opts;
        opts.docopy = false;
        opts.verification = CopyingOptions::ChecksumVerification::WhenMoves;

        Copying op(FetchItems(src_dir.native(), {"payload.bin"}, *TestEnv().vfs_native),
                   dst_dir.native() + "/",
                   dst_host,
                   opts);
        op.SetCallbackHooks(&hooks);
        op.Start();
        op.Wait();

        CHECK(op.State() == OperationState::Completed);
        CHECK(verify_failures == 0);
        CHECK_FALSE(std::filesystem::exists(src_file));
        CHECK(ReadBytes(dst_dir / "payload.bin") == payload);
    }
}

TEST_CASE(PREFIX "EffectiveArchiveCompressionLevel and zip+zstd / zlib-ng roundtrip")
{
    using nc::ops::CompressionFormat;
    using nc::ops::CompressionMethod;
    using nc::ops::CompressionOptions;
    using nc::ops::EffectiveArchiveCompressionLevel;

    // zip+zstd maps user 1..9 monotonically onto practical libarchive levels 2..8 (never level 1).
    int prev = 0;
    for( int lv = 1; lv <= 9; ++lv ) {
        const int eff = EffectiveArchiveCompressionLevel(CompressionFormat::zip, CompressionMethod::zstd, lv);
        CHECK(eff >= 2);
        CHECK(eff <= 8);
        CHECK(eff >= prev);
        prev = eff;
    }
    CHECK(EffectiveArchiveCompressionLevel(CompressionFormat::zip, CompressionMethod::zstd, -5) == 2);
    CHECK(EffectiveArchiveCompressionLevel(CompressionFormat::zip, CompressionMethod::zstd, 0) == 2);
    CHECK(EffectiveArchiveCompressionLevel(CompressionFormat::zip, CompressionMethod::zstd, 99) == 8);
    CHECK(EffectiveArchiveCompressionLevel(CompressionFormat::zip, CompressionMethod::zstd, 6) == 4);

    // Other combinations clamp cleanly to 1..9.
    CHECK(EffectiveArchiveCompressionLevel(CompressionFormat::zip, CompressionMethod::deflate, 6) == 6);
    CHECK(EffectiveArchiveCompressionLevel(CompressionFormat::tar, CompressionMethod::zstd, 1) == 1);
    CHECK(EffectiveArchiveCompressionLevel(CompressionFormat::sevenzip, CompressionMethod::zstd, 9) == 9);
    CHECK(EffectiveArchiveCompressionLevel(CompressionFormat::zip, CompressionMethod::deflate, -5) == 1);
    CHECK(EffectiveArchiveCompressionLevel(CompressionFormat::zip, CompressionMethod::deflate, 42) == 9);

    const TempTestDir tmp;
    const auto src = tmp.directory / "src";
    const auto out = tmp.directory / "out";
    REQUIRE(::mkdir(src.c_str(), 0755) == 0);
    REQUIRE(::mkdir(out.c_str(), 0755) == 0);

    // 1.5 MiB payload exercises multi-flush and >1 MiB direct-write paths in CompressionJob
    // while catching libarchive's unmapped zip+zstd L1 near-uncompressed bug.
    std::vector<uint8_t> payload(1536uz * 1024 + 97);
    const std::string_view line = "Nimble Commander compression roundtrip verification payload line 0123456789\n";
    for( size_t i = 0; i != payload.size(); ++i )
        payload[i] = static_cast<uint8_t>(line[i % line.size()]);
    REQUIRE(WriteBytes(src / "compressible.txt", payload));

    // Many small files directory verifies zip+zstd completes cleanly without per-file thread thrashing.
    const auto many_dir = src / "many_small";
    REQUIRE(::mkdir(many_dir.c_str(), 0755) == 0);
    for( int i = 0; i < 40; ++i )
        REQUIRE(WriteBytes(many_dir / fmt::format("f_{:02d}.txt", i), {'a', 'b', 'c', static_cast<uint8_t>('0' + i)}));

    const auto host = TestEnv().vfs_native;
    const auto verify_roundtrip =
        [&](const CompressionOptions &_opts, const std::string &_password, const bool _check_ratio) {
            Compression op(FetchItems(src.native(), {"compressible.txt"}, *host), out.native(), host, _password, _opts);
            op.Start();
            op.Wait();
            REQUIRE(op.State() == OperationState::Completed);

            const std::string arc_path = op.ArchivePath();
            REQUIRE(std::filesystem::exists(arc_path));
            if( _check_ratio )
                CHECK(std::filesystem::file_size(arc_path) < payload.size() / 4);

            const auto arc_host = _password.empty() ? std::make_shared<nc::vfs::ArchiveHost>(arc_path, host)
                                                    : std::make_shared<nc::vfs::ArchiveHost>(arc_path, host, _password);
            const auto file = arc_host->CreateFile("/compressible.txt");
            REQUIRE(file.has_value());
            REQUIRE((*file)->Open(VFSFlags::OF_Read).has_value());
            const auto content = (*file)->ReadFile();
            REQUIRE(content.has_value());
            CHECK(*content == payload);
            std::ignore = (*file)->Close();
        };

    verify_roundtrip({CompressionFormat::zip, CompressionMethod::zstd, 1}, "", /*_check_ratio=*/true);
    verify_roundtrip({CompressionFormat::zip, CompressionMethod::zstd, 6}, "", /*_check_ratio=*/true);
    verify_roundtrip({CompressionFormat::zip, CompressionMethod::zstd, 6}, "secret123", /*_check_ratio=*/true);
    verify_roundtrip({CompressionFormat::zip, CompressionMethod::deflate, 6}, "", /*_check_ratio=*/true);
    verify_roundtrip({CompressionFormat::zip, CompressionMethod::deflate, 6}, "secret123", /*_check_ratio=*/true);
    verify_roundtrip({CompressionFormat::zip, CompressionMethod::store, 6}, "", /*_check_ratio=*/false);
    verify_roundtrip({CompressionFormat::tar, CompressionMethod::gzip, 6}, "", /*_check_ratio=*/true);
    verify_roundtrip({CompressionFormat::tar, CompressionMethod::xz, 6}, "", /*_check_ratio=*/true);
    verify_roundtrip({CompressionFormat::tar, CompressionMethod::zstd, 3}, "", /*_check_ratio=*/true);
    verify_roundtrip({CompressionFormat::sevenzip, CompressionMethod::zstd, 6}, "", /*_check_ratio=*/true);

    // Multi-file small-file zip+zstd roundtrip.
    {
        Compression op(FetchItems(src.native(), {"many_small"}, *host),
                       out.native(),
                       host,
                       "",
                       {CompressionFormat::zip, CompressionMethod::zstd, 6});
        op.Start();
        op.Wait();
        REQUIRE(op.State() == OperationState::Completed);

        const auto arc_host = std::make_shared<nc::vfs::ArchiveHost>(op.ArchivePath(), host);
        const auto file = arc_host->CreateFile("/many_small/f_39.txt");
        REQUIRE(file.has_value());
        REQUIRE((*file)->Open(VFSFlags::OF_Read).has_value());
        const auto content = (*file)->ReadFile();
        REQUIRE(content.has_value());
        CHECK(*content == std::vector<uint8_t>{'a', 'b', 'c', static_cast<uint8_t>('0' + 39)});
    }
}

namespace {

int RunUnzipTest(const std::string &_zip_path)
{
    pid_t pid = 0;
    std::string bin = "/usr/bin/unzip";
    std::string arg1 = "-qq";
    std::string arg2 = "-t";
    std::string arg3 = _zip_path;
    char *argv[] = {bin.data(), arg1.data(), arg2.data(), arg3.data(), nullptr};
    char *envp[] = {nullptr};
    if( posix_spawn(&pid, "/usr/bin/unzip", nullptr, nullptr, argv, envp) != 0 )
        return -1;
    int status = 0;
    while( waitpid(pid, &status, 0) < 0 ) {
        if( errno != EINTR )
            return -1;
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

std::vector<uint8_t> ReadInChunks(VFSFile &_file, const size_t _chunk_size)
{
    std::vector<uint8_t> out;
    std::vector<uint8_t> buf(_chunk_size);
    while( true ) {
        const auto rc = _file.Read(buf.data(), buf.size());
        REQUIRE(rc.has_value());
        if( *rc == 0 )
            break;
        out.insert(out.end(), buf.data(), buf.data() + *rc);
    }
    return out;
}

// Inspects the ZIP Central Directory to return compression method for an exact entry filename.
std::optional<uint16_t> FindZipEntryMethod(const std::string &_zip_path, const std::string_view _entry_name)
{
    std::ifstream ifs(_zip_path, std::ios::binary);
    if( !ifs )
        return std::nullopt;
    const std::vector<uint8_t> data((std::istreambuf_iterator<char>(ifs)), std::istreambuf_iterator<char>());
    auto rd16 = [&](const size_t _off) -> uint16_t {
        return static_cast<uint16_t>(data[_off] | (static_cast<uint16_t>(data[_off + 1]) << 8u));
    };
    auto rd32 = [&](const size_t _off) -> uint32_t {
        return static_cast<uint32_t>(data[_off]) | (static_cast<uint32_t>(data[_off + 1]) << 8u) |
               (static_cast<uint32_t>(data[_off + 2]) << 16u) | (static_cast<uint32_t>(data[_off + 3]) << 24u);
    };
    for( size_t i = 0; i + 46 <= data.size(); ++i ) {
        if( rd32(i) == 0x02014b50u ) {
            const uint16_t method = rd16(i + 10);
            const uint16_t name_len = rd16(i + 28);
            if( i + 46 + name_len <= data.size() ) {
                const std::string_view name(reinterpret_cast<const char *>(data.data() + i + 46), name_len);
                if( name == _entry_name )
                    return method;
            }
        }
    }
    return std::nullopt;
}

} // namespace

TEST_CASE(PREFIX "ParallelZipWriter Auto-STORE, ZIP64 forced threshold, and pigz DEFLATE compliance")
{
    // Auto-STORE extension classification (strictly binary compressed formats; excludes .ts/.avi/.pdf/.dmg).
    CHECK(ParallelZipWriter::ShouldAutoStore("photo.jpg"));
    CHECK(ParallelZipWriter::ShouldAutoStore("dir/PHOTO.JPEG"));
    CHECK(ParallelZipWriter::ShouldAutoStore("image.png"));
    CHECK(ParallelZipWriter::ShouldAutoStore("clip.mp4"));
    CHECK(ParallelZipWriter::ShouldAutoStore("archive.zip"));
    CHECK(ParallelZipWriter::ShouldAutoStore("bundle.tar.zst"));
    CHECK(ParallelZipWriter::ShouldAutoStore("report.docx"));
    CHECK(ParallelZipWriter::ShouldAutoStore("font.woff2"));
    CHECK_FALSE(ParallelZipWriter::ShouldAutoStore("app.ts"));
    CHECK_FALSE(ParallelZipWriter::ShouldAutoStore("main.cpp"));
    CHECK_FALSE(ParallelZipWriter::ShouldAutoStore("notes.txt"));
    CHECK_FALSE(ParallelZipWriter::ShouldAutoStore("raw.avi"));
    CHECK_FALSE(ParallelZipWriter::ShouldAutoStore("doc.pdf"));
    CHECK_FALSE(ParallelZipWriter::ShouldAutoStore("disk.dmg"));
    CHECK_FALSE(ParallelZipWriter::ShouldAutoStore(".jpg"));
    CHECK_FALSE(ParallelZipWriter::ShouldAutoStore("Makefile"));

    const TempTestDir tmp;
    const auto host = TestEnv().vfs_native;

    // Exercise ZIP64 LFH, ZIP64 Data Descriptor, ZIP64 CDH, and ZIP64 EOCD/Locator on small payloads
    // by lowering the ZIP64 threshold to 512 bytes, verifying both pigz parallel DEFLATE and ZSTDMT.
    std::vector<uint8_t> exact_2mib(size_t{2} * 1024 * 1024);
    std::vector<uint8_t> odd_3mib(size_t{3} * 1024 * 1024 + 371);
    const std::string_view pattern =
        "ParallelZipWriter RFC1951 sliding-window dictionary verification block 0123456789\n";
    for( size_t i = 0; i < exact_2mib.size(); ++i )
        exact_2mib[i] = static_cast<uint8_t>(pattern[(i + (i / 4096)) % pattern.size()]);
    for( size_t i = 0; i < odd_3mib.size(); ++i )
        odd_3mib[i] = static_cast<uint8_t>(pattern[(i * 3 + (i / 65536)) % pattern.size()]);

    std::vector<uint8_t> small_text(4096);
    for( size_t i = 0; i < small_text.size(); ++i )
        small_text[i] = static_cast<uint8_t>('A' + (i % 26));

    // Incompressible pseudo-random bytes for .jpg Auto-STORE and .bin fallback-to-STORE checks.
    std::vector<uint8_t> random_bytes(8192);
    uint64_t rng = 0x9E3779B97F4A7C15ULL;
    for( auto &b : random_bytes ) {
        rng ^= rng >> 12;
        rng ^= rng << 25;
        rng ^= rng >> 27;
        b = static_cast<uint8_t>((rng * 0x2545F4914F6CDD1DULL) >> 56);
    }

    const auto run_zip64_case = [&](const CompressionMethod _method, const std::string &_name) {
        const std::string zip_path = (tmp.directory / _name).native();
        auto target = host->CreateFile(zip_path).value();
        REQUIRE(target->Open(VFSFlags::OF_Write | VFSFlags::OF_Create | VFSFlags::OF_Truncate | VFSFlags::OF_IRUsr |
                             VFSFlags::OF_IWUsr));

        uint64_t reported_bytes = 0;
        {
            ParallelZipWriter writer(
                *target, _method, 6, 4, [] { return false; }, [&](const uint64_t _n) { reported_bytes += _n; });
            writer.SetZip64ThresholdForTesting(512);

            REQUIRE(writer.AddInMemoryEntry(
                {.zip_path = "dir/", .mode = S_IFDIR | 0755, .mtime = 1700000000, .is_dir = true}, {}, false, false));
            REQUIRE(writer.AddInMemoryEntry(
                {.zip_path = "dir/small.txt", .mode = S_IFREG | 0644, .mtime = 1700000001}, small_text, true, true));
            REQUIRE(writer.AddInMemoryEntry(
                {.zip_path = "dir/empty.txt", .mode = S_IFREG | 0644, .mtime = 1700000002}, {}, true, true));
            REQUIRE(writer.AddInMemoryEntry(
                {.zip_path = "dir/photo.jpg", .mode = S_IFREG | 0644, .mtime = 1700000003}, random_bytes, true, true));
            REQUIRE(writer.AddInMemoryEntry(
                {.zip_path = "dir/random.bin", .mode = S_IFREG | 0644, .mtime = 1700000004}, random_bytes, true, true));
            const std::string sym = "small.txt";
            REQUIRE(writer.AddInMemoryEntry(
                {.zip_path = "dir/link", .mode = S_IFLNK | 0777, .mtime = 1700000005, .is_symlink = true},
                std::vector<uint8_t>(sym.begin(), sym.end()),
                false,
                false));

            auto stream_vec = [&](const std::string &_entry_path, const std::vector<uint8_t> &_src) {
                size_t pos = 0;
                const auto reader = [&](uint8_t *_dst, const size_t _max) -> std::expected<size_t, Error> {
                    if( pos >= _src.size() )
                        return 0;
                    // Deliberately return smaller chunks than 1 MiB to exercise ReadFullChunk assembly.
                    const size_t n = std::min<size_t>({_max, _src.size() - pos, 196608});
                    std::memcpy(_dst, _src.data() + pos, n);
                    pos += n;
                    return n;
                };
                REQUIRE(writer.AddStreamedFile({.zip_path = _entry_path, .mode = S_IFREG | 0644, .mtime = 1700000010},
                                               _src.size(),
                                               _src.size(),
                                               reader));
            };
            stream_vec("exact_2mib.dat", exact_2mib);
            stream_vec("odd_3mib.dat", odd_3mib);
            REQUIRE(writer.Finish());
            // API misuse after Finish() must cleanly fail with EINVAL rather than dereferencing null state.
            CHECK_FALSE(writer.AddInMemoryEntry({.zip_path = "late.txt"}, {'x'}).has_value());
            CHECK_FALSE(writer
                            .AddStreamedFile({.zip_path = "late2.txt"},
                                             10,
                                             std::nullopt,
                                             [](uint8_t *, size_t) -> std::expected<size_t, Error> { return 0; })
                            .has_value());
        }
        REQUIRE(target->Close());

        CHECK(reported_bytes == small_text.size() + random_bytes.size() * 2 + exact_2mib.size() + odd_3mib.size());

        // Auto-STORE (.jpg) and incompressible fallback (.bin) must both be stored as method 0.
        CHECK(FindZipEntryMethod(zip_path, "dir/photo.jpg") == 0u);
        CHECK(FindZipEntryMethod(zip_path, "dir/random.bin") == 0u);
        CHECK(FindZipEntryMethod(zip_path, "dir/empty.txt") == 0u);
        if( _method == CompressionMethod::deflate ) {
            CHECK(FindZipEntryMethod(zip_path, "dir/small.txt") == 8u);
            CHECK(FindZipEntryMethod(zip_path, "exact_2mib.dat") == 8u);
            CHECK(RunUnzipTest(zip_path) == 0);
        }
        else if( _method == CompressionMethod::zstd ) {
            CHECK(FindZipEntryMethod(zip_path, "dir/small.txt") == 93u);
            CHECK(FindZipEntryMethod(zip_path, "exact_2mib.dat") == 93u);
        }

        // Verify every entry byte-for-byte via ArchiveHost (both whole-buffer ReadFile and chunked Read).
        const auto arc = std::make_shared<nc::vfs::ArchiveHost>(zip_path, host);
        auto check_entry = [&](const char *_path, const std::vector<uint8_t> &_expected) {
            auto f = arc->CreateFile(_path).value();
            REQUIRE(f->Open(VFSFlags::OF_Read));
            const auto whole = f->ReadFile();
            REQUIRE(whole.has_value());
            CHECK(*whole == _expected);
            REQUIRE(f->Close());

            auto f2 = arc->CreateFile(_path).value();
            REQUIRE(f2->Open(VFSFlags::OF_Read));
            CHECK(ReadInChunks(*f2, 13107) == _expected);
            REQUIRE(f2->Close());
        };
        check_entry("/dir/small.txt", small_text);
        check_entry("/dir/empty.txt", {});
        check_entry("/dir/photo.jpg", random_bytes);
        check_entry("/dir/random.bin", random_bytes);
        check_entry("/exact_2mib.dat", exact_2mib);
        check_entry("/odd_3mib.dat", odd_3mib);

        const auto link_target = arc->ReadSymlink("/dir/link");
        REQUIRE(link_target.has_value());
        CHECK(*link_target == "small.txt");
    };

    run_zip64_case(CompressionMethod::deflate, "zip64_deflate.zip");
    run_zip64_case(CompressionMethod::zstd, "zip64_zstd.zip");

    // Verify streamed entry in the [m_Zip64Limit - 4 MiB, m_Zip64Limit) band (ZIP64 LFH/DD emitted
    // while actual uncomp & comp sizes stay below m_Zip64Limit) plus pigz levels 1 & 9 and unknown exact_size.
    for( const int level : {1, 9} ) {
        const std::string zip_path = (tmp.directory / fmt::format("zip64_band_L{}.zip", level)).native();
        auto target = host->CreateFile(zip_path).value();
        REQUIRE(target->Open(VFSFlags::OF_Write | VFSFlags::OF_Create | VFSFlags::OF_Truncate | VFSFlags::OF_IRUsr |
                             VFSFlags::OF_IWUsr));
        {
            ParallelZipWriter writer(*target, CompressionMethod::deflate, level, 4, [] { return false; });
            // 6 MiB limit -> dd_limit = 2 MiB; odd_3mib (3 MiB) falls in [2 MiB, 6 MiB).
            writer.SetZip64ThresholdForTesting(6ULL * 1024ULL * 1024ULL);

            size_t pos1 = 0;
            REQUIRE(writer.AddStreamedFile({.zip_path = "band_3mib.dat", .mode = S_IFREG | 0644, .mtime = 1700000020},
                                           odd_3mib.size(),
                                           odd_3mib.size(),
                                           [&](uint8_t *_dst, const size_t _max) -> std::expected<size_t, Error> {
                                               if( pos1 >= odd_3mib.size() )
                                                   return 0;
                                               const size_t n = std::min(_max, odd_3mib.size() - pos1);
                                               std::memcpy(_dst, odd_3mib.data() + pos1, n);
                                               pos1 += n;
                                               return n;
                                           }));

            // Unknown exact size (non-native VFS stream): forces ZIP64 DD + consistent CDH.
            size_t pos2 = 0;
            REQUIRE(writer.AddStreamedFile({.zip_path = "unknown_sz.dat", .mode = S_IFREG | 0644, .mtime = 1700000021},
                                           small_text.size(),
                                           std::nullopt,
                                           [&](uint8_t *_dst, const size_t _max) -> std::expected<size_t, Error> {
                                               if( pos2 >= small_text.size() )
                                                   return 0;
                                               const size_t n = std::min(_max, small_text.size() - pos2);
                                               std::memcpy(_dst, small_text.data() + pos2, n);
                                               pos2 += n;
                                               return n;
                                           }));
            REQUIRE(writer.Finish());
        }
        REQUIRE(target->Close());

        CHECK(RunUnzipTest(zip_path) == 0);
        const auto arc = std::make_shared<nc::vfs::ArchiveHost>(zip_path, host);
        {
            auto f = arc->CreateFile("/band_3mib.dat").value();
            REQUIRE(f->Open(VFSFlags::OF_Read));
            CHECK(f->ReadFile().value() == odd_3mib);
            REQUIRE(f->Close());
        }
        {
            auto f = arc->CreateFile("/unknown_sz.dat").value();
            REQUIRE(f->Open(VFSFlags::OF_Read));
            CHECK(f->ReadFile().value() == small_text);
            REQUIRE(f->Close());
        }
    }
}

TEST_CASE(PREFIX "CompressionJob parallel ZIP multi-file tree, xattrs, >8MiB pigz/ZSTDMT, and cancel cleanup")
{
    const TempTestDir tmp;
    const auto tree = tmp.directory / "tree";
    const auto out = tmp.directory / "out";
    REQUIRE(::mkdir(tree.c_str(), 0755) == 0);
    REQUIRE(::mkdir(out.c_str(), 0755) == 0);
    REQUIRE(::mkdir((tree / "empty_dir").c_str(), 0755) == 0);
    REQUIRE(::mkdir((tree / "文档").c_str(), 0755) == 0);

    std::map<std::string, std::vector<uint8_t>> expected_files;
    for( int i = 0; i < 120; ++i ) {
        const std::string name = fmt::format("file_{:03d}.txt", i);
        std::vector<uint8_t> body(static_cast<size_t>(i * 317));
        for( size_t j = 0; j < body.size(); ++j )
            body[j] = static_cast<uint8_t>('a' + ((i + j) % 26));
        REQUIRE(WriteBytes(tree / name, body));
        expected_files["/tree/" + name] = std::move(body);
    }

    const std::vector<uint8_t> cjk_body = {'h', 'e', 'l', 'l', 'o', '-', 'u', 't', 'f', '8'};
    REQUIRE(WriteBytes(tree / "文档/测试报告_2026.txt", cjk_body));
    expected_files["/tree/文档/测试报告_2026.txt"] = cjk_body;

    // Attach a native extended attribute to verify __MACOSX/._... AppleDouble emission.
    const std::string xattr_val = "nc-parallel-zip-ea-value";
    REQUIRE(::setxattr((tree / "file_001.txt").c_str(), "com.nc.test.ea", xattr_val.data(), xattr_val.size(), 0, 0) ==
            0);

    // Symlink inside tree.
    REQUIRE(::symlink("file_001.txt", (tree / "sym_link").c_str()) == 0);

    // Already-compressed .png extension for Auto-STORE check.
    std::vector<uint8_t> png_stub(4096, 0x5Au);
    REQUIRE(WriteBytes(tree / "icon.png", png_stub));
    expected_files["/tree/icon.png"] = png_stub;

    const auto host = TestEnv().vfs_native;

    for( const CompressionMethod method :
         {CompressionMethod::deflate, CompressionMethod::zstd, CompressionMethod::store} ) {
        Compression op(FetchItems(tmp.directory.native(), {"tree"}, *host),
                       out.native(),
                       host,
                       "",
                       {CompressionFormat::zip, method, 6});
        op.Start();
        op.Wait();
        REQUIRE(op.State() == OperationState::Completed);
        const std::string arc_path = op.ArchivePath();
        REQUIRE(std::filesystem::exists(arc_path));

        if( method != CompressionMethod::zstd )
            CHECK(RunUnzipTest(arc_path) == 0);
        CHECK(FindZipEntryMethod(arc_path, "tree/icon.png") == 0u);

        const auto arc = std::make_shared<nc::vfs::ArchiveHost>(arc_path, host);
        for( const auto &[path, expected] : expected_files ) {
            auto f = arc->CreateFile(path).value();
            REQUIRE(f->Open(VFSFlags::OF_Read));
            const auto content = f->ReadFile();
            REQUIRE(content.has_value());
            CHECK(*content == expected);
            REQUIRE(f->Close());
        }

        // Verify symlink and empty directory preserved.
        const auto sym = arc->ReadSymlink("/tree/sym_link");
        REQUIRE(sym.has_value());
        CHECK(*sym == "file_001.txt");
        const auto empty_st = arc->Stat("/tree/empty_dir", VFSFlags::F_NoFollow);
        REQUIRE(empty_st.has_value());
        CHECK(S_ISDIR(empty_st->mode));

        // Verify extended attribute round-tripped via AppleDouble companion.
        auto ea_file = arc->CreateFile("/tree/file_001.txt").value();
        REQUIRE(ea_file->Open(VFSFlags::OF_Read));
        std::string got_ea(xattr_val.size(), '\0');
        const auto ea_sz = ea_file->XAttrGet("com.nc.test.ea", got_ea.data(), got_ea.size());
        REQUIRE(ea_sz.has_value());
        CHECK(*ea_sz == xattr_val.size());
        CHECK(got_ea == xattr_val);
        REQUIRE(ea_file->Close());

        // Non-native VFS source re-compression: compress directly from ArchiveHost into a new parallel ZIP.
        if( method == CompressionMethod::deflate ) {
            auto arc_listing = arc->FetchDirectoryListing("/tree", VFSFlags::F_NoDotDot).value();
            std::vector<VFSListingItem> arc_items;
            for( unsigned i = 0; i < arc_listing->Count(); ++i ) {
                if( arc_listing->Filename(i) == "file_010.txt" || arc_listing->Filename(i) == "icon.png" )
                    arc_items.push_back(arc_listing->Item(i));
            }
            REQUIRE(arc_items.size() == 2);
            Compression reop(
                std::move(arc_items), out.native(), host, "", {CompressionFormat::zip, CompressionMethod::zstd, 4});
            reop.Start();
            reop.Wait();
            REQUIRE(reop.State() == OperationState::Completed);
            const auto re_arc = std::make_shared<nc::vfs::ArchiveHost>(reop.ArchivePath(), host);
            auto rf = re_arc->CreateFile("/file_010.txt").value();
            REQUIRE(rf->Open(VFSFlags::OF_Read));
            CHECK(rf->ReadFile().value() == expected_files["/tree/file_010.txt"]);
            REQUIRE(rf->Close());
        }
    }

    // > 8 MiB single files exercise pigz parallel DEFLATE and ZSTDMT streaming end-to-end.
    const auto big_dir = tmp.directory / "big";
    REQUIRE(::mkdir(big_dir.c_str(), 0755) == 0);
    std::vector<uint8_t> big_payload(size_t{10} * 1024 * 1024 + 123);
    const std::string_view line = "Giant file parallel pigz DEFLATE & ZSTDMT end-to-end integrity check 0123456789\n";
    for( size_t i = 0; i < big_payload.size(); ++i )
        big_payload[i] = static_cast<uint8_t>(line[(i + (i / 8192)) % line.size()]);
    REQUIRE(WriteBytes(big_dir / "big_odd.bin", big_payload));

    for( const CompressionMethod method : {CompressionMethod::deflate, CompressionMethod::zstd} ) {
        Compression op(FetchItems(big_dir.native(), {"big_odd.bin"}, *host),
                       out.native(),
                       host,
                       "",
                       {CompressionFormat::zip, method, 6});
        op.Start();
        op.Wait();
        REQUIRE(op.State() == OperationState::Completed);
        const std::string arc_path = op.ArchivePath();
        REQUIRE(std::filesystem::file_size(arc_path) < big_payload.size() / 4);
        if( method == CompressionMethod::deflate )
            CHECK(RunUnzipTest(arc_path) == 0);

        const auto arc = std::make_shared<nc::vfs::ArchiveHost>(arc_path, host);
        auto f = arc->CreateFile("/big_odd.bin").value();
        REQUIRE(f->Open(VFSFlags::OF_Read));
        CHECK(f->ReadFile().value() == big_payload);
        REQUIRE(f->Close());
    }

    // Cancellation mid-operation must terminate promptly without leaving a partial archive behind.
    {
        const auto cancel_out = tmp.directory / "cancel_out";
        REQUIRE(::mkdir(cancel_out.c_str(), 0755) == 0);
        Compression op(FetchItems(tmp.directory.native(), {"tree"}, *host),
                       cancel_out.native(),
                       host,
                       "",
                       {CompressionFormat::zip, CompressionMethod::deflate, 9});
        std::atomic<bool> stopped_triggered{false};
        op.SetItemStatusCallback([&](const ItemStateReport &) {
            if( !stopped_triggered.exchange(true) )
                op.Stop();
        });
        op.Start();
        op.Wait();
        CHECK((op.State() == OperationState::Stopped || op.State() == OperationState::Completed));
        if( op.State() == OperationState::Stopped )
            CHECK_FALSE(std::filesystem::exists(op.ArchivePath()));
    }
}

#undef PREFIX

} // namespace NativeBulkScanAndOpsTests
