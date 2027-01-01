// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "TestEnv.h"
#include <Base/algo.h>
#include <VFS/ArcLA.h>
#include <VFS/Native.h>
#include "../source/ArcLA/ArchiveMutation.h"
#include "../source/ArcLA/ZipFastRewriter.h"
#include <atomic>
#include <cerrno>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <libarchive/archive.h>
#include <libarchive/archive_entry.h>
#include <string>
#include <sys/stat.h>
#include <utility>
#include <vector>

using namespace nc;
using namespace nc::vfs;

#undef PREFIX
#define PREFIX "ArchiveWrite "

namespace {

enum class TestArcFormat : uint8_t {
    Zip,
    ZipEncrypted,
    Tar,
    TarGz,
    TarBz2,
    TarXz,
    TarZst,
    SevenZip,
};

struct SeedEntry {
    std::string path; // relative path inside archive (no leading '/')
    std::string content;
    mode_t mode = S_IFREG | 0644;
    std::string symlink_target;

    SeedEntry(std::string _path,
              std::string _content = {},
              mode_t _mode = S_IFREG | 0644,
              std::string _symlink_target = {})
        : path(std::move(_path)), content(std::move(_content)), mode(_mode), symlink_target(std::move(_symlink_target))
    {
    }
};

std::string CreateSeedArchive(const std::filesystem::path &_dir,
                              const std::string &_filename,
                              const TestArcFormat _format,
                              const std::vector<SeedEntry> &_entries,
                              const std::string &_password = {})
{
    const std::string full_path = (_dir / _filename).native();
    struct archive *a = archive_write_new();
    REQUIRE(a != nullptr);
    auto free_a = at_scope_end([&] { archive_write_free(a); });

    switch( _format ) {
        case TestArcFormat::Zip:
        case TestArcFormat::ZipEncrypted:
            REQUIRE(archive_write_set_format_zip(a) == ARCHIVE_OK);
            REQUIRE(archive_write_add_filter_none(a) == ARCHIVE_OK);
            if( _format == TestArcFormat::ZipEncrypted ) {
                REQUIRE(archive_write_set_options(a, "zip:encryption=aes256") == ARCHIVE_OK);
                REQUIRE(archive_write_set_options(a, "zip:experimental") == ARCHIVE_OK);
                REQUIRE(archive_write_set_passphrase(a, _password.c_str()) == ARCHIVE_OK);
            }
            break;
        case TestArcFormat::Tar:
            REQUIRE(archive_write_set_format_pax(a) == ARCHIVE_OK);
            REQUIRE(archive_write_add_filter_none(a) == ARCHIVE_OK);
            break;
        case TestArcFormat::TarGz:
            REQUIRE(archive_write_set_format_pax(a) == ARCHIVE_OK);
            REQUIRE(archive_write_add_filter_gzip(a) == ARCHIVE_OK);
            break;
        case TestArcFormat::TarBz2:
            REQUIRE(archive_write_set_format_pax(a) == ARCHIVE_OK);
            REQUIRE(archive_write_add_filter_bzip2(a) == ARCHIVE_OK);
            break;
        case TestArcFormat::TarXz:
            REQUIRE(archive_write_set_format_pax(a) == ARCHIVE_OK);
            REQUIRE(archive_write_add_filter_xz(a) == ARCHIVE_OK);
            break;
        case TestArcFormat::TarZst:
            REQUIRE(archive_write_set_format_pax(a) == ARCHIVE_OK);
            REQUIRE(archive_write_add_filter_zstd(a) == ARCHIVE_OK);
            break;
        case TestArcFormat::SevenZip:
            REQUIRE(archive_write_set_format_7zip(a) == ARCHIVE_OK);
            REQUIRE(archive_write_add_filter_none(a) == ARCHIVE_OK);
            break;
    }

    archive_write_set_bytes_in_last_block(a, 1);
    REQUIRE(archive_write_open_filename(a, full_path.c_str()) == ARCHIVE_OK);

    for( const auto &e : _entries ) {
        struct archive_entry *ae = archive_entry_new();
        REQUIRE(ae != nullptr);
        auto free_ae = at_scope_end([&] { archive_entry_free(ae); });

        archive_entry_set_pathname(ae, e.path.c_str());
        archive_entry_set_mode(ae, e.mode);
        archive_entry_set_mtime(ae, 1700000000, 0);
        if( S_ISDIR(e.mode) ) {
            archive_entry_set_filetype(ae, AE_IFDIR);
            archive_entry_set_size(ae, 0);
        }
        else if( S_ISLNK(e.mode) ) {
            archive_entry_set_filetype(ae, AE_IFLNK);
            archive_entry_set_symlink(ae, e.symlink_target.c_str());
            archive_entry_set_size(ae, 0);
        }
        else {
            archive_entry_set_filetype(ae, AE_IFREG);
            archive_entry_set_size(ae, static_cast<la_int64_t>(e.content.size()));
        }

        REQUIRE(archive_write_header(a, ae) == ARCHIVE_OK);
        if( S_ISREG(e.mode) && !e.content.empty() ) {
            const la_ssize_t written = archive_write_data(a, e.content.data(), e.content.size());
            REQUIRE(written == static_cast<la_ssize_t>(e.content.size()));
        }
    }

    REQUIRE(archive_write_close(a) == ARCHIVE_OK);
    return full_path;
}

std::string ReadFileAll(VFSHost &_host, std::string_view _path)
{
    const auto file = _host.CreateFile(_path).value();
    REQUIRE(file->Open(VFSFlags::OF_Read));
    const auto data = file->ReadFile();
    REQUIRE(data.has_value());
    REQUIRE(file->Close());
    return {reinterpret_cast<const char *>(data->data()), data->size()};
}

void WriteFileAll(VFSHost &_host,
                  std::string_view _path,
                  std::string_view _content,
                  unsigned long _flags = VFSFlags::OF_Write | VFSFlags::OF_Create | VFSFlags::OF_Truncate |
                                         VFSFlags::OF_IRUsr | VFSFlags::OF_IWUsr | VFSFlags::OF_IRGrp)
{
    const auto file = _host.CreateFile(_path).value();
    REQUIRE(file->Open(_flags));
    if( !_content.empty() ) {
        const auto written = file->Write(_content.data(), _content.size());
        REQUIRE(written.has_value());
        REQUIRE(*written == _content.size());
    }
    REQUIRE(file->Close());
}

} // namespace

TEST_CASE(PREFIX "ArchiveFormatInfo editability rules and path normalization")
{
    using arc::ArchiveFormatInfo;
    CHECK(ArchiveFormatInfo::IsEditableFormat(ARCHIVE_FORMAT_ZIP, ARCHIVE_FILTER_NONE, 1, false, false));
    CHECK(ArchiveFormatInfo::IsEditableFormat(ARCHIVE_FORMAT_ZIP, ARCHIVE_FILTER_NONE, 1, true, true));
    CHECK_FALSE(ArchiveFormatInfo::IsEditableFormat(ARCHIVE_FORMAT_ZIP, ARCHIVE_FILTER_NONE, 1, true, false));
    CHECK_FALSE(ArchiveFormatInfo::IsEditableFormat(ARCHIVE_FORMAT_ZIP, ARCHIVE_FILTER_GZIP, 2, false, false));

    CHECK(ArchiveFormatInfo::IsEditableFormat(ARCHIVE_FORMAT_7ZIP, ARCHIVE_FILTER_NONE, 1, false, false));
    CHECK_FALSE(ArchiveFormatInfo::IsEditableFormat(ARCHIVE_FORMAT_7ZIP, ARCHIVE_FILTER_NONE, 1, true, true));

    CHECK(
        ArchiveFormatInfo::IsEditableFormat(ARCHIVE_FORMAT_TAR_PAX_INTERCHANGE, ARCHIVE_FILTER_NONE, 1, false, false));
    CHECK(ArchiveFormatInfo::IsEditableFormat(ARCHIVE_FORMAT_TAR_USTAR, ARCHIVE_FILTER_GZIP, 2, false, false));
    CHECK(ArchiveFormatInfo::IsEditableFormat(ARCHIVE_FORMAT_TAR_GNUTAR, ARCHIVE_FILTER_BZIP2, 2, false, false));
    CHECK(ArchiveFormatInfo::IsEditableFormat(ARCHIVE_FORMAT_TAR_PAX_RESTRICTED, ARCHIVE_FILTER_XZ, 2, false, false));
    CHECK(
        ArchiveFormatInfo::IsEditableFormat(ARCHIVE_FORMAT_TAR_PAX_INTERCHANGE, ARCHIVE_FILTER_ZSTD, 2, false, false));
    CHECK_FALSE(ArchiveFormatInfo::IsEditableFormat(ARCHIVE_FORMAT_TAR_USTAR, ARCHIVE_FILTER_GZIP, 3, false, false));
    CHECK_FALSE(
        ArchiveFormatInfo::IsEditableFormat(ARCHIVE_FORMAT_TAR_USTAR, ARCHIVE_FILTER_COMPRESS, 2, false, false));

    CHECK_FALSE(ArchiveFormatInfo::IsEditableFormat(ARCHIVE_FORMAT_RAR, ARCHIVE_FILTER_NONE, 1, false, false));
    CHECK_FALSE(ArchiveFormatInfo::IsEditableFormat(ARCHIVE_FORMAT_RAR_V5, ARCHIVE_FILTER_NONE, 1, false, false));
    CHECK_FALSE(ArchiveFormatInfo::IsEditableFormat(ARCHIVE_FORMAT_ISO9660, ARCHIVE_FILTER_NONE, 1, false, false));
    CHECK_FALSE(ArchiveFormatInfo::IsEditableFormat(ARCHIVE_FORMAT_CPIO, ARCHIVE_FILTER_NONE, 1, false, false));

    CHECK(arc::NormalizeArchivePath("/") == "/");
    CHECK(arc::NormalizeArchivePath("///") == "/");
    CHECK(arc::NormalizeArchivePath("/a//b/c/") == "/a/b/c");
    CHECK_FALSE(arc::NormalizeArchivePath("").has_value());
    CHECK_FALSE(arc::NormalizeArchivePath("relative/path").has_value());
    CHECK_FALSE(arc::NormalizeArchivePath("/a/../b").has_value());
    CHECK_FALSE(arc::NormalizeArchivePath("/a/./b").has_value());
}

TEST_CASE(PREFIX "ZIP full CRUD, rename subtree, symlink, append, and metadata persistence")
{
    const TestDir dir;
    const std::string arc_path = CreateSeedArchive(dir.directory,
                                                   "edit.zip",
                                                   TestArcFormat::Zip,
                                                   {
                                                       {"hello.txt", "hello"},
                                                       {"sub/", "", S_IFDIR | 0755},
                                                       {"sub/a.txt", "alpha"},
                                                   });

    auto host = std::make_shared<ArchiveHost>(arc_path, TestEnv().vfs_native);
    REQUIRE(host->IsWritable());
    CHECK_FALSE(host->IsImmutableFS());

    // Create new file & check OF_NoExist
    WriteFileAll(*host, "/new.txt", "brand new");
    CHECK(ReadFileAll(*host, "/new.txt") == "brand new");

    {
        const auto excl = host->CreateFile("/new.txt").value();
        const auto rc = excl->Open(VFSFlags::OF_Write | VFSFlags::OF_Create | VFSFlags::OF_NoExist);
        REQUIRE_FALSE(rc.has_value());
        CHECK(rc.error() == Error{Error::POSIX, EEXIST});
    }

    // Overwrite and append
    WriteFileAll(*host, "/hello.txt", "updated");
    CHECK(ReadFileAll(*host, "/hello.txt") == "updated");

    WriteFileAll(*host, "/hello.txt", " world", VFSFlags::OF_Write | VFSFlags::OF_Append);
    CHECK(ReadFileAll(*host, "/hello.txt") == "updated world");

    // Create directory, symlink, and nested file
    REQUIRE(host->CreateDirectory("/docs", 0750));
    REQUIRE(host->IsDirectory("/docs", 0));
    WriteFileAll(*host, "/docs/readme.md", "# Title\n");
    REQUIRE(host->CreateSymlink("/docs/link.md", "readme.md"));
    CHECK(host->ReadSymlink("/docs/link.md").value() == "readme.md");

    // SetPermissions & SetTimes
    REQUIRE(host->SetPermissions("/new.txt", 0755));
    const time_t custom_mtime = 1712345600;
    REQUIRE(host->SetTimes("/new.txt", std::nullopt, custom_mtime, std::nullopt, std::nullopt));

    // Rename directory subtree
    REQUIRE(host->Rename("/sub", "/renamed_sub"));
    CHECK_FALSE(host->Exists("/sub"));
    CHECK(host->IsDirectory("/renamed_sub", 0));
    CHECK(ReadFileAll(*host, "/renamed_sub/a.txt") == "alpha");

    // Non-empty RemoveDirectory fails, then Unlink + RemoveDirectory succeeds
    const auto rm_nonempty = host->RemoveDirectory("/renamed_sub");
    REQUIRE_FALSE(rm_nonempty.has_value());
    CHECK(rm_nonempty.error() == Error{Error::POSIX, ENOTEMPTY});
    REQUIRE(host->Unlink("/renamed_sub/a.txt"));
    REQUIRE(host->RemoveDirectory("/renamed_sub"));
    CHECK_FALSE(host->Exists("/renamed_sub"));

    // Reload completely fresh ArchiveHost from disk to verify persisted bytes
    auto reloaded = std::make_shared<ArchiveHost>(arc_path, TestEnv().vfs_native);
    CHECK(ReadFileAll(*reloaded, "/hello.txt") == "updated world");
    CHECK(ReadFileAll(*reloaded, "/new.txt") == "brand new");
    CHECK(ReadFileAll(*reloaded, "/docs/readme.md") == "# Title\n");
    CHECK(reloaded->ReadSymlink("/docs/link.md").value() == "readme.md");
    CHECK_FALSE(reloaded->Exists("/sub"));
    CHECK_FALSE(reloaded->Exists("/renamed_sub"));

    const auto st = reloaded->Stat("/new.txt", VFSFlags::F_NoFollow).value();
    CHECK((st.mode & 0777) == 0755);
    CHECK(st.mtime.tv_sec == custom_mtime);
}

TEST_CASE(PREFIX "TAR family and 7z archive editing round-trips")
{
    const TestDir dir;
    const std::pair<std::string, TestArcFormat> formats[] = {
        {"sample.tar", TestArcFormat::Tar},
        {"sample.tar.gz", TestArcFormat::TarGz},
        {"sample.tar.bz2", TestArcFormat::TarBz2},
        {"sample.tar.xz", TestArcFormat::TarXz},
        {"sample.tar.zst", TestArcFormat::TarZst},
        {"sample.7z", TestArcFormat::SevenZip},
    };

    for( const auto &[filename, fmt] : formats ) {
        INFO("Format: " << filename);
        const std::string arc_path = CreateSeedArchive(dir.directory,
                                                       filename,
                                                       fmt,
                                                       {
                                                           {"keep.txt", "original"},
                                                           {"drop.txt", "to delete"},
                                                       });

        auto host = std::make_shared<ArchiveHost>(arc_path, TestEnv().vfs_native);
        REQUIRE(host->IsWritable());

        {
            VFSHost::WriteBatchGuard batch(host);
            WriteFileAll(*host, "/added.txt", "new payload");
            REQUIRE(host->Unlink("/drop.txt"));
            REQUIRE(host->Rename("/keep.txt", "/kept.txt"));
            REQUIRE(batch.Commit());
        }

        auto reloaded = std::make_shared<ArchiveHost>(arc_path, TestEnv().vfs_native);
        CHECK(ReadFileAll(*reloaded, "/kept.txt") == "original");
        CHECK(ReadFileAll(*reloaded, "/added.txt") == "new payload");
        CHECK_FALSE(reloaded->Exists("/drop.txt"));
        CHECK_FALSE(reloaded->Exists("/keep.txt"));
    }
}

TEST_CASE(PREFIX "Encrypted ZIP preserves AES-256 encryption across edits")
{
    const TestDir dir;
    const std::string password = "test-secret-password";
    const std::string arc_path = CreateSeedArchive(dir.directory,
                                                   "secret.zip",
                                                   TestArcFormat::ZipEncrypted,
                                                   {
                                                       {"secret.txt", "top secret"},
                                                   },
                                                   password);

    auto host = std::make_shared<ArchiveHost>(arc_path, TestEnv().vfs_native, password);
    REQUIRE(host->IsWritable());
    WriteFileAll(*host, "/added_secret.txt", "classified");

    // Opening without password must fail with ENEEDAUTH
    bool threw_auth = false;
    try {
        std::ignore = std::make_shared<ArchiveHost>(arc_path, TestEnv().vfs_native);
    } catch( const ErrorException &e ) {
        threw_auth = (e.error() == Error{Error::POSIX, ENEEDAUTH});
    }
    CHECK(threw_auth);

    // Opening with password succeeds and reads both old and new entries
    auto reloaded = std::make_shared<ArchiveHost>(arc_path, TestEnv().vfs_native, password);
    CHECK(ReadFileAll(*reloaded, "/secret.txt") == "top secret");
    CHECK(ReadFileAll(*reloaded, "/added_secret.txt") == "classified");
}

TEST_CASE(PREFIX "WriteBatchGuard coalesces mutations into single rewrite and supports Abort and nesting")
{
    const TestDir dir;
    const std::string arc_path = CreateSeedArchive(dir.directory, "batch.zip", TestArcFormat::Zip, {{"seed.txt", "s"}});

    auto host = std::make_shared<ArchiveHost>(arc_path, TestEnv().vfs_native);
    struct stat st_before{};
    REQUIRE(::stat(arc_path.c_str(), &st_before) == 0);

    // Nested batch: no disk rewrite until outermost commits
    {
        VFSHost::WriteBatchGuard outer(host);
        {
            VFSHost::WriteBatchGuard inner(host);
            REQUIRE(host->CreateDirectory("/batchdir", 0755));
            WriteFileAll(*host, "/batchdir/f1.txt", "one");
            WriteFileAll(*host, "/batchdir/f2.txt", "two");
            REQUIRE(inner.Commit());
        }

        // Still not rewritten on disk yet (same inode)
        struct stat st_mid{};
        REQUIRE(::stat(arc_path.c_str(), &st_mid) == 0);
        CHECK(st_mid.st_ino == st_before.st_ino);

        // Transaction-local reads see staged files and dirs before commit
        CHECK(host->IsDirectory("/batchdir", 0));
        CHECK(ReadFileAll(*host, "/batchdir/f1.txt") == "one");
        const auto listing = host->FetchDirectoryListing("/batchdir", VFSFlags::F_NoDotDot).value();
        CHECK(listing->Count() == 2);

        REQUIRE(outer.Commit());
    }

    auto reloaded = std::make_shared<ArchiveHost>(arc_path, TestEnv().vfs_native);
    CHECK(ReadFileAll(*reloaded, "/batchdir/f1.txt") == "one");
    CHECK(ReadFileAll(*reloaded, "/batchdir/f2.txt") == "two");

    // Aborted batch leaves archive untouched on disk
    struct stat st_committed{};
    REQUIRE(::stat(arc_path.c_str(), &st_committed) == 0);
    {
        VFSHost::WriteBatchGuard aborted(host);
        WriteFileAll(*host, "/should_not_exist.txt", "discard me");
        REQUIRE(host->Unlink("/seed.txt"));
        CHECK(host->Exists("/should_not_exist.txt"));
        CHECK_FALSE(host->Exists("/seed.txt"));
        // Destroy without calling Commit()
    }

    struct stat st_after_abort{};
    REQUIRE(::stat(arc_path.c_str(), &st_after_abort) == 0);
    CHECK(st_after_abort.st_ino == st_committed.st_ino);
    CHECK(host->Exists("/seed.txt"));
    CHECK_FALSE(host->Exists("/should_not_exist.txt"));
}

TEST_CASE(PREFIX "External modification conflict returns ESTALE without clobbering archive")
{
    const TestDir dir;
    const std::string arc_path =
        CreateSeedArchive(dir.directory, "conflict.zip", TestArcFormat::Zip, {{"a.txt", "v1"}});

    auto host = std::make_shared<ArchiveHost>(arc_path, TestEnv().vfs_native);

    // Replace the archive externally on disk with different content
    const std::string ext_path =
        CreateSeedArchive(dir.directory, "conflict_ext.zip", TestArcFormat::Zip, {{"external.txt", "from outside"}});
    REQUIRE(::rename(ext_path.c_str(), arc_path.c_str()) == 0);

    const auto rc = host->CreateDirectory("/should_fail", 0755);
    REQUIRE_FALSE(rc.has_value());
    CHECK(rc.error() == Error{Error::POSIX, ESTALE});

    // External content must remain intact
    auto check_host = std::make_shared<ArchiveHost>(arc_path, TestEnv().vfs_native);
    CHECK(ReadFileAll(*check_host, "/external.txt") == "from outside");
    CHECK_FALSE(check_host->Exists("/should_fail"));
}

TEST_CASE(PREFIX "Cancellation during commit leaves original archive intact with no temp files left")
{
    const TestDir dir;
    const std::string arc_path =
        CreateSeedArchive(dir.directory, "cancel.zip", TestArcFormat::Zip, {{"a.txt", "orig"}});

    auto host = std::make_shared<ArchiveHost>(arc_path, TestEnv().vfs_native);
    const auto rc = host->CreateDirectory("/cancelled_dir", 0755, [] { return true; });
    REQUIRE_FALSE(rc.has_value());
    CHECK(rc.error() == Error{Error::POSIX, ECANCELED});

    auto reloaded = std::make_shared<ArchiveHost>(arc_path, TestEnv().vfs_native);
    CHECK(ReadFileAll(*reloaded, "/a.txt") == "orig");
    CHECK_FALSE(reloaded->Exists("/cancelled_dir"));

    // Verify no stray .nc-tmp-* files remain in parent directory
    int file_count = 0;
    for( const auto &entry : std::filesystem::directory_iterator(dir.directory) ) {
        CHECK(entry.path().filename().native().find(".nc-tmp-") == std::string::npos);
        ++file_count;
    }
    CHECK(file_count == 1);
}

TEST_CASE(PREFIX "Deleting last entry in ZIP keeps archive valid and editable")
{
    const TestDir dir;
    const std::string arc_path =
        CreateSeedArchive(dir.directory, "emptyable.zip", TestArcFormat::Zip, {{"only.txt", "1"}});

    auto host = std::make_shared<ArchiveHost>(arc_path, TestEnv().vfs_native);
    REQUIRE(host->Unlink("/only.txt"));
    CHECK_FALSE(host->Exists("/only.txt"));
    CHECK(host->IsWritable());

    WriteFileAll(*host, "/revived.txt", "back again");
    auto reloaded = std::make_shared<ArchiveHost>(arc_path, TestEnv().vfs_native);
    CHECK(ReadFileAll(*reloaded, "/revived.txt") == "back again");
}

TEST_CASE(PREFIX "ObserveDirectoryChanges notifies on commit and SetEditingEnabled disables writes")
{
    const TestDir dir;
    const std::string arc_path = CreateSeedArchive(dir.directory, "obs.zip", TestArcFormat::Zip, {{"a.txt", "1"}});

    auto host = std::make_shared<ArchiveHost>(arc_path, TestEnv().vfs_native);
    REQUIRE(host->IsDirectoryChangeObservationAvailable("/"));

    std::atomic_int notifications{0};
    {
        auto ticket = host->ObserveDirectoryChanges("/", [&] { ++notifications; });
        REQUIRE(static_cast<bool>(ticket));
        REQUIRE(host->CreateDirectory("/d1", 0755));
        CHECK(notifications.load() == 1);
    }
    // After ticket destroyed, no further notifications
    REQUIRE(host->CreateDirectory("/d2", 0755));
    CHECK(notifications.load() == 1);

    // Aborted file writer (destroyed without Close) must not mutate archive
    {
        const auto file = host->CreateFile("/never_closed.txt").value();
        REQUIRE(file->Open(VFSFlags::OF_Write | VFSFlags::OF_Create));
        REQUIRE(file->Write("partial", 7).has_value());
    }
    CHECK_FALSE(host->Exists("/never_closed.txt"));

    // Global editing switch disables IsWritable and rejects writes with ENOTSUP
    auto restore = at_scope_end([] { ArchiveHost::SetEditingEnabled(true); });
    ArchiveHost::SetEditingEnabled(false);
    CHECK_FALSE(host->IsWritable());
    CHECK(host->IsImmutableFS());
    const auto rc = host->CreateDirectory("/blocked", 0755);
    REQUIRE_FALSE(rc.has_value());
    CHECK(rc.error() == Error{Error::POSIX, ENOTSUP});
}

namespace {

// Scans a ZIP file's Central Directory and returns (method, comp_size, crc32) for _target_name.
struct ZipCDMeta {
    uint16_t method = 0;
    uint32_t comp_size = 0;
    uint32_t crc32 = 0;
};

std::optional<ZipCDMeta> ReadZipCDMeta(const std::string &_zip_path, const std::string_view _target_name)
{
    std::ifstream in(_zip_path, std::ios::binary);
    if( !in )
        return std::nullopt;
    const std::vector<uint8_t> bytes((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    auto u16 = [&](size_t off) -> uint16_t { return static_cast<uint16_t>(bytes[off] | (bytes[off + 1] << 8u)); };
    auto u32 = [&](size_t off) -> uint32_t {
        return static_cast<uint32_t>(bytes[off]) | (static_cast<uint32_t>(bytes[off + 1]) << 8u) |
               (static_cast<uint32_t>(bytes[off + 2]) << 16u) | (static_cast<uint32_t>(bytes[off + 3]) << 24u);
    };
    if( bytes.size() < 22 )
        return std::nullopt;
    for( size_t i = bytes.size() - 22 + 1; i-- > 0; ) {
        if( u32(i) == 0x06054b50u && i + 22 + u16(i + 20) == bytes.size() ) {
            const uint32_t cd_size = u32(i + 12);
            const uint32_t cd_off = u32(i + 16);
            size_t pos = cd_off;
            while( pos + 46 <= cd_off + cd_size ) {
                if( u32(pos) != 0x02014b50u )
                    break;
                const uint16_t name_len = u16(pos + 28);
                const uint16_t extra_len = u16(pos + 30);
                const uint16_t comment_len = u16(pos + 32);
                const std::string_view name(reinterpret_cast<const char *>(bytes.data() + pos + 46), name_len);
                if( name == _target_name ) {
                    return ZipCDMeta{
                        .method = u16(pos + 10),
                        .comp_size = u32(pos + 20),
                        .crc32 = u32(pos + 16),
                    };
                }
                pos += 46 + name_len + extra_len + comment_len;
            }
            break;
        }
    }
    return std::nullopt;
}

// Wraps NativeHost while simulating a remote Upload-paradigm VFS whose Rename refuses to overwrite
// an existing target (combining FTP/WebDAV Upload semantics with SFTP v3 non-overwriting rename).
class SimulatedRemoteUploadFile final : public VFSFile
{
public:
    SimulatedRemoteUploadFile(VFSFilePtr _inner, std::atomic_int &_upload_size_calls)
        : VFSFile(_inner->Path(), _inner->Host()), m_Inner(std::move(_inner)), m_UploadSizeCalls(_upload_size_calls)
    {
    }

    std::expected<void, Error> Open(unsigned long _flags, const VFSCancelChecker &_cancel) override
    {
        m_Writing = (_flags & VFSFlags::OF_Write) != 0;
        m_UploadSizeSet = false;
        return m_Inner->Open(_flags, _cancel);
    }
    bool IsOpened() const override { return m_Inner->IsOpened(); }
    std::expected<void, Error> Close() override { return m_Inner->Close(); }
    ReadParadigm GetReadParadigm() const override { return ReadParadigm::Sequential; }
    WriteParadigm GetWriteParadigm() const override { return WriteParadigm::Upload; }
    std::expected<void, Error> SetUploadSize(size_t _size) override
    {
        m_UploadSizeSet = true;
        ++m_UploadSizeCalls;
        return m_Inner->SetUploadSize(_size);
    }
    std::expected<size_t, Error> Read(void *_buf, size_t _size) override { return m_Inner->Read(_buf, _size); }
    std::expected<size_t, Error> Write(const void *_buf, size_t _size) override
    {
        if( m_Writing && !m_UploadSizeSet )
            return std::unexpected(Error{Error::POSIX, EINVAL});
        return m_Inner->Write(_buf, _size);
    }
    std::expected<uint64_t, Error> Pos() const override { return m_Inner->Pos(); }
    std::expected<uint64_t, Error> Size() const override { return m_Inner->Size(); }
    bool Eof() const override { return m_Inner->Eof(); }

private:
    VFSFilePtr m_Inner;
    std::atomic_int &m_UploadSizeCalls;
    bool m_Writing = false;
    bool m_UploadSizeSet = false;
};

class SimulatedRemoteHost final : public Host
{
public:
    explicit SimulatedRemoteHost(VFSHostPtr _backing) : Host("/", nullptr, "sim_remote"), m_Backing(std::move(_backing))
    {
    }

    bool IsNativeFS() const noexcept override { return false; }
    bool IsWritable() const override { return true; }
    std::expected<VFSStat, Error>
    Stat(std::string_view _path, unsigned long _flags, const VFSCancelChecker &_cancel) override
    {
        return m_Backing->Stat(_path, _flags, _cancel);
    }
    std::expected<VFSStatFS, Error> StatFS(std::string_view _path, const VFSCancelChecker &_cancel) override
    {
        return m_Backing->StatFS(_path, _cancel);
    }
    std::expected<std::shared_ptr<VFSFile>, Error> CreateFile(std::string_view _path,
                                                              const VFSCancelChecker &_cancel) override
    {
        auto inner = m_Backing->CreateFile(_path, _cancel);
        if( !inner )
            return inner;
        return std::make_shared<SimulatedRemoteUploadFile>(std::move(*inner), m_UploadSizeCalls);
    }
    std::expected<void, Error> Unlink(std::string_view _path, const VFSCancelChecker &_cancel) override
    {
        return m_Backing->Unlink(_path, _cancel);
    }
    std::expected<void, Error>
    SetPermissions(std::string_view _path, uint16_t _mode, const VFSCancelChecker &_cancel) override
    {
        return m_Backing->SetPermissions(_path, _mode, _cancel);
    }
    std::expected<void, Error>
    Rename(std::string_view _old_path, std::string_view _new_path, const VFSCancelChecker &_cancel) override
    {
        if( m_Backing->Exists(_new_path, _cancel) ) {
            ++m_RefusedOverwriteRenames;
            return std::unexpected(Error{Error::POSIX, EEXIST});
        }
        return m_Backing->Rename(_old_path, _new_path, _cancel);
    }

    int UploadSizeCalls() const noexcept { return m_UploadSizeCalls.load(); }
    int RefusedOverwriteRenames() const noexcept { return m_RefusedOverwriteRenames.load(); }

private:
    VFSHostPtr m_Backing;
    std::atomic_int m_UploadSizeCalls{0};
    std::atomic_int m_RefusedOverwriteRenames{0};
};

} // namespace

TEST_CASE(PREFIX "ZipFastRewriter preserves untouched BZip2 entry verbatim and streams large >256KB files")
{
    const TestDir dir;
    const std::string arc_path = (dir.directory / "fast_path.zip").native();

    // Build a ZIP where kept.txt is compressed with BZip2 (method 12), which libarchive's default
    // ZIP writer (Deflate, method 8) would change if recompressed.
    const std::string kept_payload(4096, 'B');
    {
        struct archive *a = archive_write_new();
        REQUIRE(a != nullptr);
        auto free_a = at_scope_end([&] { archive_write_free(a); });
        REQUIRE(archive_write_set_format_zip(a) == ARCHIVE_OK);
        REQUIRE(archive_write_set_options(a, "zip:compression=bzip2") == ARCHIVE_OK);
        REQUIRE(archive_write_open_filename(a, arc_path.c_str()) == ARCHIVE_OK);

        auto add = [&](const char *_name, std::string_view _data) {
            struct archive_entry *ae = archive_entry_new();
            auto free_ae = at_scope_end([&] { archive_entry_free(ae); });
            archive_entry_set_pathname(ae, _name);
            archive_entry_set_filetype(ae, AE_IFREG);
            archive_entry_set_perm(ae, 0644);
            archive_entry_set_size(ae, static_cast<la_int64_t>(_data.size()));
            archive_entry_set_mtime(ae, 1700000000, 0);
            REQUIRE(archive_write_header(a, ae) == ARCHIVE_OK);
            REQUIRE(archive_write_data(a, _data.data(), _data.size()) == static_cast<la_ssize_t>(_data.size()));
        };
        add("kept.bin", kept_payload);
        add("drop.txt", "gone");
        REQUIRE(archive_write_close(a) == ARCHIVE_OK);
    }

    const auto before_meta = ReadZipCDMeta(arc_path, "kept.bin");
    REQUIRE(before_meta.has_value());
    REQUIRE(before_meta->method == 12); // BZip2

    // Build a >256KB payload to exercise ZipFastRewriter's streaming Data Descriptor path.
    constexpr size_t kBigSize = 400ULL * 1024ULL;
    std::string big_payload;
    big_payload.reserve(kBigSize);
    for( size_t i = 0; i < kBigSize; ++i )
        big_payload.push_back(static_cast<char>('A' + (i % 26)));

    auto host = std::make_shared<ArchiveHost>(arc_path, TestEnv().vfs_native);
    {
        VFSHost::WriteBatchGuard batch(host);
        REQUIRE(host->Unlink("/drop.txt"));
        WriteFileAll(*host, "/small.txt", "hello fast zip");
        WriteFileAll(*host, "/big.bin", big_payload);
        REQUIRE(batch.Commit());
    }

    // Verify kept.bin retained exact BZip2 method, compressed size, and CRC32 (zero recompression!).
    const auto after_meta = ReadZipCDMeta(arc_path, "kept.bin");
    REQUIRE(after_meta.has_value());
    CHECK(after_meta->method == 12);
    CHECK(after_meta->comp_size == before_meta->comp_size);
    CHECK(after_meta->crc32 == before_meta->crc32);

    // Reload fresh ArchiveHost and verify all entries read back byte-for-byte cleanly.
    auto reloaded = std::make_shared<ArchiveHost>(arc_path, TestEnv().vfs_native);
    CHECK(ReadFileAll(*reloaded, "/kept.bin") == kept_payload);
    CHECK(ReadFileAll(*reloaded, "/small.txt") == "hello fast zip");
    CHECK(ReadFileAll(*reloaded, "/big.bin") == big_payload);
    CHECK_FALSE(reloaded->Exists("/drop.txt"));
}

TEST_CASE(PREFIX "Nested editable archives (outer.zip containing inner.zip) cascade commits cleanly")
{
    const TestDir dir;
    const std::string inner_disk =
        CreateSeedArchive(dir.directory, "inner.zip", TestArcFormat::Zip, {{"inside.txt", "v1"}});

    std::ifstream in(inner_disk, std::ios::binary);
    const std::string inner_bytes((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    REQUIRE(!inner_bytes.empty());

    const std::string outer_disk = CreateSeedArchive(dir.directory,
                                                     "outer.zip",
                                                     TestArcFormat::Zip,
                                                     {
                                                         {"sibling.txt", "untouched"},
                                                         {"inner.zip", inner_bytes},
                                                     });

    auto outer_host = std::make_shared<ArchiveHost>(outer_disk, TestEnv().vfs_native);
    REQUIRE(outer_host->IsWritable());
    auto inner_host = std::make_shared<ArchiveHost>("/inner.zip", outer_host);
    REQUIRE(inner_host->IsWritable());

    {
        VFSHost::WriteBatchGuard batch(inner_host);
        WriteFileAll(*inner_host, "/inside.txt", "v2-updated");
        REQUIRE(inner_host->CreateDirectory("/deep", 0755));
        WriteFileAll(*inner_host, "/deep/new.txt", "nested payload");
        REQUIRE(batch.Commit());
    }

    // Reload completely fresh outer -> inner chain from disk.
    auto outer_reloaded = std::make_shared<ArchiveHost>(outer_disk, TestEnv().vfs_native);
    CHECK(ReadFileAll(*outer_reloaded, "/sibling.txt") == "untouched");
    auto inner_reloaded = std::make_shared<ArchiveHost>("/inner.zip", outer_reloaded);
    CHECK(ReadFileAll(*inner_reloaded, "/inside.txt") == "v2-updated");
    CHECK(ReadFileAll(*inner_reloaded, "/deep/new.txt") == "nested payload");
}

TEST_CASE(PREFIX "ArchiveHost edits cleanly over Upload-paradigm non-overwrite-rename remote parent")
{
    const TestDir dir;
    const std::string arc_path = CreateSeedArchive(dir.directory, "remote.zip", TestArcFormat::Zip, {{"a.txt", "old"}});

    auto remote_parent = std::make_shared<SimulatedRemoteHost>(TestEnv().vfs_native);
    auto host = std::make_shared<ArchiveHost>(arc_path, remote_parent);
    REQUIRE(host->IsWritable());

    WriteFileAll(*host, "/a.txt", "remote-updated");
    WriteFileAll(*host, "/b.txt", "remote-added");

    CHECK(remote_parent->UploadSizeCalls() >= 2);
    CHECK(remote_parent->RefusedOverwriteRenames() >= 2);

    // No stray .nc-tmp- or .nc-bak- files left behind
    int file_count = 0;
    for( const auto &entry : std::filesystem::directory_iterator(dir.directory) ) {
        const std::string name = entry.path().filename().native();
        CHECK(name.find(".nc-tmp-") == std::string::npos);
        CHECK(name.find(".nc-bak-") == std::string::npos);
        ++file_count;
    }
    CHECK(file_count == 1);

    auto reloaded = std::make_shared<ArchiveHost>(arc_path, TestEnv().vfs_native);
    CHECK(ReadFileAll(*reloaded, "/a.txt") == "remote-updated");
    CHECK(ReadFileAll(*reloaded, "/b.txt") == "remote-added");
}

TEST_CASE(PREFIX "ZipFastRewriter buffers large multi-entry rewrites, flushes errors, and pre-validates corrupt LFHs")
{
    const TestDir dir;

    // 1. Multi-entry ZIP (> 600 small entries -> spans multiple 256 KiB read-ahead & write buffers).
    std::vector<SeedEntry> seed;
    seed.reserve(600);
    for( int i = 0; i < 600; ++i )
        seed.emplace_back(fmt::format("e_{:04d}.txt", i), fmt::format("payload_{:04d}_abcdefghij", i));
    const std::string many_zip = CreateSeedArchive(dir.directory, "many.zip", TestArcFormat::Zip, seed);

    auto host = std::make_shared<ArchiveHost>(many_zip, TestEnv().vfs_native);
    {
        VFSHost::WriteBatchGuard batch(host);
        REQUIRE(host->Unlink("/e_0005.txt"));
        REQUIRE(host->Rename("/e_0010.txt", "/renamed_0010.txt"));
        WriteFileAll(*host, "/newly_added.txt", "brand new tail entry");
        REQUIRE(batch.Commit());
    }
    auto reloaded = std::make_shared<ArchiveHost>(many_zip, TestEnv().vfs_native);
    CHECK_FALSE(reloaded->Exists("/e_0005.txt"));
    CHECK_FALSE(reloaded->Exists("/e_0010.txt"));
    CHECK(ReadFileAll(*reloaded, "/renamed_0010.txt") == "payload_0010_abcdefghij");
    CHECK(ReadFileAll(*reloaded, "/e_0599.txt") == "payload_0599_abcdefghij");
    CHECK(ReadFileAll(*reloaded, "/newly_added.txt") == "brand new tail entry");

    // 2. Corrupt LFH magic in source ZIP must return std::nullopt and write ZERO bytes to _out_file.
    {
        class CountingFailOutFile final : public VFSFile
        {
        public:
            explicit CountingFailOutFile(bool _fail_on_write)
                : VFSFile("/out.zip", VFSHost::DummyHost()), m_Fail(_fail_on_write)
            {
            }
            bool IsOpened() const override { return true; }
            WriteParadigm GetWriteParadigm() const override { return WriteParadigm::Sequential; }
            std::expected<size_t, Error> Write(const void * /*_buf*/, const size_t _size) override
            {
                write_calls++;
                bytes_written += _size;
                if( m_Fail )
                    return std::unexpected(Error{Error::POSIX, ENOSPC});
                return _size;
            }
            size_t write_calls = 0;
            size_t bytes_written = 0;

        private:
            bool m_Fail = false;
        };

        const std::string small_zip =
            CreateSeedArchive(dir.directory, "corrupt_src.zip", TestArcFormat::Zip, {{"k.txt", "abc"}});
        std::ifstream in(small_zip, std::ios::binary);
        std::vector<uint8_t> raw((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
        in.close();
        REQUIRE(raw.size() > 30);

        // Corrupt LFH signature at byte 0.
        raw[0] = 0x00;
        const std::string corrupt_zip = (dir.directory / "corrupt_lfh.zip").native();
        {
            std::ofstream out(corrupt_zip, std::ios::binary);
            out.write(reinterpret_cast<const char *>(raw.data()), static_cast<std::streamsize>(raw.size()));
        }

        const auto src_file = TestEnv().vfs_native->CreateFile(corrupt_zip).value();
        REQUIRE(src_file->Open(VFSFlags::OF_Read));
        arc::ArchiveOverlay overlay;
        CountingFailOutFile out_file(false);
        const auto res = arc::TryRewriteZipFast(*src_file, 1, overlay, out_file);
        CHECK_FALSE(res.has_value());
        CHECK(out_file.write_calls == 0);
        CHECK(out_file.bytes_written == 0);
        REQUIRE(src_file->Close());

        // 3. Flush failure on _out_file must propagate the POSIX error (never silently succeed).
        const auto valid_src = TestEnv().vfs_native->CreateFile(small_zip).value();
        REQUIRE(valid_src->Open(VFSFlags::OF_Read));
        CountingFailOutFile failing_out(true);
        const auto flush_res = arc::TryRewriteZipFast(*valid_src, 1, overlay, failing_out);
        REQUIRE(flush_res.has_value());
        REQUIRE_FALSE(flush_res->has_value());
        CHECK(flush_res->error() == Error{Error::POSIX, ENOSPC});
        CHECK(failing_out.write_calls == 1);
        REQUIRE(valid_src->Close());
    }
}

TEST_CASE(PREFIX "OF_Append open failure propagates error instead of truncating existing entry")
{
    const TestDir dir;
    const std::string arc_path =
        CreateSeedArchive(dir.directory, "append_fail.zip", TestArcFormat::Zip, {{"keep.txt", "important data"}});

    auto host = std::make_shared<ArchiveHost>(arc_path, TestEnv().vfs_native);
    const auto file = host->CreateFile("/keep.txt").value();
    const auto open_rc = file->Open(VFSFlags::OF_Write | VFSFlags::OF_Append, [] { return true; });
    REQUIRE_FALSE(open_rc.has_value());
    CHECK(open_rc.error() == Error{Error::POSIX, ECANCELED});
    CHECK_FALSE(file->IsOpened());

    // Original archive entry must remain intact and un-truncated.
    CHECK(ReadFileAll(*host, "/keep.txt") == "important data");
    auto reloaded = std::make_shared<ArchiveHost>(arc_path, TestEnv().vfs_native);
    CHECK(ReadFileAll(*reloaded, "/keep.txt") == "important data");
}

#undef PREFIX
