// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "TestEnv.h"
#include <Base/algo.h>
#include <VFS/ArchiveInspection.h>
#include <VFS/Native.h>
#include <VFS/VFSGenericMemReadOnlyFile.h>
#include <libarchive/archive.h>
#include <libarchive/archive_entry.h>
#include <cstdint>
#include <cstring>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <string>
#include <string_view>
#include <unistd.h>
#include <vector>

#define PREFIX "ArchiveInspection "

namespace ArchiveInspectionTest {

using namespace nc::vfs;

struct ArchiveSpecEntry {
    std::string path;
    std::string content;
    bool is_dir = false;
    time_t mtime = 1700000000;
};

static std::vector<uint8_t> BuildArchiveBytes(const std::vector<ArchiveSpecEntry> &_entries,
                                              const bool _as_tar_gz = false,
                                              const bool _encrypt_zip = false)
{
    std::vector<uint8_t> output;
    struct archive *arc = archive_write_new();
    REQUIRE(arc != nullptr);

    if( _as_tar_gz ) {
        REQUIRE(archive_write_add_filter_gzip(arc) == ARCHIVE_OK);
        REQUIRE(archive_write_set_format_pax_restricted(arc) == ARCHIVE_OK);
    }
    else {
        REQUIRE(archive_write_set_format_zip(arc) == ARCHIVE_OK);
        if( _encrypt_zip ) {
            REQUIRE(archive_write_set_options(arc, "zip:encryption=zipcrypt") == ARCHIVE_OK);
            REQUIRE(archive_write_set_passphrase(arc, "secret") == ARCHIVE_OK);
        }
    }

    const auto write_cb = [](struct archive *, void *_client, const void *_buf, size_t _len) -> la_ssize_t {
        auto *out = static_cast<std::vector<uint8_t> *>(_client);
        const auto *src = static_cast<const uint8_t *>(_buf);
        out->insert(out->end(), src, src + _len);
        return static_cast<la_ssize_t>(_len);
    };

    REQUIRE(archive_write_open(arc, &output, nullptr, write_cb, nullptr) == ARCHIVE_OK);

    for( const auto &item : _entries ) {
        struct archive_entry *e = archive_entry_new();
        REQUIRE(e != nullptr);
        archive_entry_set_pathname(e, item.path.c_str());
        archive_entry_set_mtime(e, item.mtime, 0);
        if( item.is_dir ) {
            archive_entry_set_filetype(e, AE_IFDIR);
            archive_entry_set_perm(e, 0755);
            archive_entry_set_size(e, 0);
            REQUIRE(archive_write_header(arc, e) == ARCHIVE_OK);
        }
        else {
            archive_entry_set_filetype(e, AE_IFREG);
            archive_entry_set_perm(e, 0644);
            archive_entry_set_size(e, static_cast<la_int64_t>(item.content.size()));
            REQUIRE(archive_write_header(arc, e) == ARCHIVE_OK);
            if( !item.content.empty() ) {
                const la_ssize_t written = archive_write_data(arc, item.content.data(), item.content.size());
                REQUIRE(written == static_cast<la_ssize_t>(item.content.size()));
            }
        }
        archive_entry_free(e);
    }

    REQUIRE(archive_write_close(arc) == ARCHIVE_OK);
    REQUIRE(archive_write_free(arc) == ARCHIVE_OK);
    return output;
}

static std::vector<uint8_t> BuildRawGzipBytes(const std::string_view _payload)
{
    std::vector<uint8_t> output;
    struct archive *arc = archive_write_new();
    REQUIRE(arc != nullptr);
    REQUIRE(archive_write_add_filter_gzip(arc) == ARCHIVE_OK);
    REQUIRE(archive_write_set_format_raw(arc) == ARCHIVE_OK);
    archive_write_set_bytes_in_last_block(arc, 1);

    const auto write_cb = [](struct archive *, void *_client, const void *_buf, size_t _len) -> la_ssize_t {
        auto *out = static_cast<std::vector<uint8_t> *>(_client);
        const auto *src = static_cast<const uint8_t *>(_buf);
        out->insert(out->end(), src, src + _len);
        return static_cast<la_ssize_t>(_len);
    };

    REQUIRE(archive_write_open(arc, &output, nullptr, write_cb, nullptr) == ARCHIVE_OK);
    struct archive_entry *e = archive_entry_new();
    archive_entry_set_filetype(e, AE_IFREG);
    archive_entry_set_perm(e, 0644);
    archive_entry_set_size(e, static_cast<la_int64_t>(_payload.size()));
    REQUIRE(archive_write_header(arc, e) == ARCHIVE_OK);
    REQUIRE(archive_write_data(arc, _payload.data(), _payload.size()) == static_cast<la_ssize_t>(_payload.size()));
    archive_entry_free(e);
    REQUIRE(archive_write_close(arc) == ARCHIVE_OK);
    REQUIRE(archive_write_free(arc) == ARCHIVE_OK);
    return output;
}

static std::shared_ptr<GenericMemReadOnlyFile> MakeMemFile(const char *_path, const std::vector<uint8_t> &_bytes)
{
    auto file = std::make_shared<GenericMemReadOnlyFile>(_path, VFSHost::DummyHost(), _bytes.data(), _bytes.size());
    REQUIRE(file->Open(VFSFlags::OF_Read));
    return file;
}

TEST_CASE(PREFIX "Inspects ZIP entries, Unicode names, sizes, and timestamps")
{
    const auto bytes = BuildArchiveBytes({
        {.path = "proj/", .is_dir = true},
        {.path = "proj/中文测试.txt", .content = "hello world!", .mtime = 1710000000},
        {.path = "proj/sub/data.bin", .content = std::string(1024, 'A'), .mtime = 1710000100},
    });
    const auto file = MakeMemFile("/test/sample.zip", bytes);
    const auto res = InspectArchiveFile(file, "/test/sample.zip");

    CHECK(res.status == ArchiveInspectionStatus::Ok);
    CHECK(res.format_name == "ZIP");
    CHECK(res.dir_count == 1);
    CHECK(res.file_count == 2);
    CHECK(res.uncompressed_size == 12 + 1024);
    CHECK_FALSE(res.has_encrypted_entries);
    CHECK_FALSE(res.truncated);
    REQUIRE(res.entries.size() == 3);
    CHECK(res.entries[0].path == "proj");
    CHECK(res.entries[0].is_dir);
    CHECK(res.entries[1].path == "proj/中文测试.txt");
    CHECK(res.entries[1].uncompressed_size == 12);
    CHECK(res.entries[1].mtime == 1710000000);
    CHECK(res.entries[2].path == "proj/sub/data.bin");
    CHECK(res.entries[2].uncompressed_size == 1024);
}

TEST_CASE(PREFIX "Recognizes valid empty ZIP")
{
    const auto bytes = BuildArchiveBytes({});
    const auto file = MakeMemFile("/test/empty.zip", bytes);
    const auto res = InspectArchiveFile(file, "/test/empty.zip");

    CHECK(res.status == ArchiveInspectionStatus::Ok);
    CHECK(res.format_name == "ZIP");
    CHECK(res.entries.empty());
    CHECK(res.file_count == 0);
    CHECK(res.dir_count == 0);
}

TEST_CASE(PREFIX "Inspects TAR.GZ container format badge and contents")
{
    const auto bytes = BuildArchiveBytes(
        {
            {.path = "pkg-1.0/README.md", .content = "# Title\n"},
            {.path = "pkg-1.0/src/main.cpp", .content = "int main() {}\n"},
        },
        true);
    const auto file = MakeMemFile("/test/pkg-1.0.tar.gz", bytes);
    const auto res = InspectArchiveFile(file, "/test/pkg-1.0.tar.gz");

    CHECK(res.status == ArchiveInspectionStatus::Ok);
    CHECK(res.format_name == "TAR · GZIP");
    CHECK(res.is_streaming_format);
    CHECK(res.file_count == 2);
    CHECK(res.uncompressed_size == 22);
    REQUIRE(res.entries.size() == 2);
    CHECK(res.entries[0].path == "pkg-1.0/README.md");
    CHECK(res.entries[1].path == "pkg-1.0/src/main.cpp");
}

TEST_CASE(PREFIX "Inspects single-file raw GZIP without decompressing payload")
{
    const std::string payload(8192, 'Z');
    const auto bytes = BuildRawGzipBytes(payload);
    const auto file = MakeMemFile("/test/report.txt.gz", bytes);
    const auto res = InspectArchiveFile(file, "/test/report.txt.gz");

    CHECK(res.status == ArchiveInspectionStatus::Ok);
    CHECK(res.format_name == "GZIP");
    CHECK(res.is_streaming_format);
    CHECK(res.uncompressed_size_unknown);
    CHECK(res.file_count == 1);
    REQUIRE(res.entries.size() == 1);
    CHECK(res.entries[0].path == "report.txt");
    CHECK_FALSE(res.entries[0].is_dir);
}

TEST_CASE(PREFIX "Defers large streaming archive unless force_scan is set")
{
    const auto bytes = BuildArchiveBytes({{.path = "a.txt", .content = std::string(4096, 'x')}}, true);
    const auto file = MakeMemFile("/test/huge.tar.gz", bytes);

    ArchiveInspectionOptions opts;
    opts.streaming_auto_scan_limit = 64;
    opts.force_scan = false;
    const auto deferred = InspectArchiveFile(file, "/test/huge.tar.gz", opts);
    CHECK(deferred.status == ArchiveInspectionStatus::DeferredLargeArchive);
    CHECK(deferred.is_streaming_format);
    CHECK(deferred.entries.empty());

    opts.force_scan = true;
    const auto forced = InspectArchiveFile(file, "/test/huge.tar.gz", opts);
    CHECK(forced.status == ArchiveInspectionStatus::Ok);
    CHECK(forced.file_count == 1);
}

TEST_CASE(PREFIX "Enforces max_entries truncation limit")
{
    std::vector<ArchiveSpecEntry> specs;
    specs.reserve(12);
    for( int i = 0; i < 12; ++i )
        specs.push_back({.path = "file_" + std::to_string(i) + ".txt", .content = "ok"});

    const auto bytes = BuildArchiveBytes(specs);
    const auto file = MakeMemFile("/test/many.zip", bytes);

    ArchiveInspectionOptions opts;
    opts.max_entries = 5;
    const auto res = InspectArchiveFile(file, "/test/many.zip", opts);
    CHECK(res.status == ArchiveInspectionStatus::Ok);
    CHECK(res.truncated);
    CHECK(res.entries.size() == 5);
}

TEST_CASE(PREFIX "Lists encrypted-data ZIP entries without prompting for password")
{
    const auto bytes = BuildArchiveBytes(
        {
            {.path = "secret/notes.txt", .content = "top secret"},
        },
        false,
        true);
    const auto file = MakeMemFile("/test/encrypted.zip", bytes);
    const auto res = InspectArchiveFile(file, "/test/encrypted.zip");

    CHECK(res.status == ArchiveInspectionStatus::Ok);
    CHECK(res.has_encrypted_entries);
    REQUIRE(res.entries.size() == 1);
    CHECK(res.entries[0].path == "secret/notes.txt");
    CHECK(res.entries[0].is_encrypted);
}

TEST_CASE(PREFIX "Respects cancellation checker and rejects invalid or empty files")
{
    const auto bytes = BuildArchiveBytes({{.path = "a.txt", .content = "abc"}});
    const auto file = MakeMemFile("/test/cancel.zip", bytes);
    const auto cancelled = InspectArchiveFile(file, "/test/cancel.zip", {}, [] { return true; });
    CHECK(cancelled.status == ArchiveInspectionStatus::Cancelled);

    const std::vector<uint8_t> garbage = {'N', 'O', 'T', 'A', 'Z', 'I', 'P', '!'};
    const auto bad_file = MakeMemFile("/test/fake.zip", garbage);
    CHECK(InspectArchiveFile(bad_file, "/test/fake.zip").status == ArchiveInspectionStatus::NotAnArchive);

    const std::string empty;
    auto zero_file = std::make_shared<GenericMemReadOnlyFile>("/test/zero.zip", VFSHost::DummyHost(), empty.c_str(), 0);
    REQUIRE(zero_file->Open(VFSFlags::OF_Read));
    CHECK(InspectArchiveFile(zero_file, "/test/zero.zip").status == ArchiveInspectionStatus::NotAnArchive);
}

TEST_CASE(PREFIX "InspectArchive works on native filesystem path")
{
    std::string tmpl = (std::filesystem::temp_directory_path() / "nc-arc-inspect-XXXXXX").native();
    std::vector<char> buf(tmpl.begin(), tmpl.end());
    buf.push_back('\0');
    REQUIRE(mkdtemp(buf.data()) != nullptr);
    const std::filesystem::path tmp_dir{buf.data()};
    const auto cleanup = at_scope_end([&] {
        std::error_code ec;
        std::filesystem::remove_all(tmp_dir, ec);
    });
    const auto zip_path = tmp_dir / "native.zip";
    const auto bytes = BuildArchiveBytes({{.path = "dir/hello.txt", .content = "native"}});
    {
        std::ofstream ofs(zip_path, std::ios::binary);
        ofs.write(reinterpret_cast<const char *>(bytes.data()), static_cast<std::streamsize>(bytes.size()));
    }
    const auto host = TestEnv().vfs_native;
    const auto res = InspectArchive(host, zip_path.native());
    CHECK(res.status == ArchiveInspectionStatus::Ok);
    CHECK(res.format_name == "ZIP");
    REQUIRE(res.entries.size() == 1);
    CHECK(res.entries[0].path == "dir/hello.txt");
}

TEST_CASE(PREFIX "Helper predicates classify streaming paths and labels")
{
    CHECK(IsStreamingArchivePath("/a/b.tar.gz"));
    CHECK(IsStreamingArchivePath("/a/b.TGZ"));
    CHECK(IsStreamingArchivePath("/a/b.tar.xz"));
    CHECK(IsStreamingArchivePath("/a/b.zst"));
    CHECK_FALSE(IsStreamingArchivePath("/a/b.zip"));
    CHECK_FALSE(IsStreamingArchivePath("/a/b.7z"));
    CHECK_FALSE(IsStreamingArchivePath("/a/b.tar"));
    CHECK(GuessArchiveFormatLabel("/a/b.tar.gz") == "TAR · GZIP");
    CHECK(GuessArchiveFormatLabel("/a/b.7z") == "7-Zip");
    CHECK(GuessArchiveFormatLabel("/a/b.zip") == "ZIP");
}

} // namespace ArchiveInspectionTest

#undef PREFIX
