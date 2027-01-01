// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "Tests.h"
#include "TestEnv.h"
#include "../source/NativeBulkScan.h"
#include "../source/Copying/SourceItems.h"
#include "../include/Operations/Copying.h"
#include "../include/Operations/Compression.h"
#include "../include/Operations/AttrsChanging.h"
#include <Base/algo.h>
#include <VFS/ArcLA.h>
#include <VFS/Native.h>
#include <algorithm>
#include <cerrno>
#include <fcntl.h>
#include <fstream>
#include <map>
#include <sys/acl.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/xattr.h>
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
          "CopyingJob preserves xattrs, ACLs, dir perms/times/immutable, and double-buffered SHA-256 verification")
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

    // 5 MiB file (> 2 x 2 MiB buffer) exercises double-buffered VerifyCopiedFile overlap.
    std::vector<uint8_t> big_payload(5uz * 1024 * 1024 + 137);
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
    const std::vector<uint8_t> f2_data(64 * 1024, 0x42);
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

#undef PREFIX

} // namespace NativeBulkScanAndOpsTests
