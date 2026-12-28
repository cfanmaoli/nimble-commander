// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "TestEnv.h"
#include <Base/algo.h>
#include <VFS/ArchiveInspection.h>
#include <VFS/Native.h>
#include <VFS/VFSGenericMemReadOnlyFile.h>
#include <libarchive/archive.h>
#include <libarchive/archive_entry.h>
#include <zlib.h>
#include <array>
#include <chrono>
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
    CHECK_FALSE(IsStreamingArchivePath("/a/b.lz"));
    CHECK_FALSE(IsStreamingArchivePath("/a/b.tlz"));
    CHECK_FALSE(IsStreamingArchivePath("/a/b.lzo"));
    CHECK_FALSE(IsStreamingArchivePath("/a/b.z"));
    CHECK(GuessArchiveFormatLabel("/a/b.tar.gz") == "TAR · GZIP");
    CHECK(GuessArchiveFormatLabel("/a/b.7z") == "7-Zip");
    CHECK(GuessArchiveFormatLabel("/a/b.zip") == "ZIP");
}

static void AppendBE16(std::vector<uint8_t> &_out, const uint16_t _v)
{
    _out.push_back(static_cast<uint8_t>((_v >> 8U) & 0xFFU));
    _out.push_back(static_cast<uint8_t>(_v & 0xFFU));
}

static void AppendBE64(std::vector<uint8_t> &_out, const uint64_t _v)
{
    for( int shift = 56; shift >= 0; shift -= 8 )
        _out.push_back(static_cast<uint8_t>((_v >> static_cast<unsigned>(shift)) & 0xFFU));
}

static void AppendLE64(std::vector<uint8_t> &_out, const uint64_t _v)
{
    for( int shift = 0; shift < 64; shift += 8 )
        _out.push_back(static_cast<uint8_t>((_v >> static_cast<unsigned>(shift)) & 0xFFU));
}

static std::vector<uint8_t> ZlibCompressBytes(const std::vector<uint8_t> &_plain)
{
    uLongf dest_len = compressBound(static_cast<uLong>(_plain.size()));
    std::vector<uint8_t> out(dest_len);
    REQUIRE(compress2(out.data(), &dest_len, _plain.data(), static_cast<uLong>(_plain.size()), Z_BEST_COMPRESSION) ==
            Z_OK);
    out.resize(dest_len);
    return out;
}

TEST_CASE(PREFIX "Meters outer decompression bombs and supports concatenated GZIP streams")
{
    SECTION("Blocks raw gzip decompression bomb exceeding max_decompressed_bytes during probe")
    {
        const std::string bomb_payload(2ULL * 1024ULL * 1024ULL, 'A');
        const auto gz_bytes = BuildRawGzipBytes(bomb_payload);
        REQUIRE(gz_bytes.size() < 64ULL * 1024ULL);
        const auto file = MakeMemFile("/test/bomb.bin.gz", gz_bytes);

        ArchiveInspectionOptions opts;
        opts.max_decompressed_bytes = 4ULL * 1024ULL;
        const auto res = InspectArchiveFile(file, "/test/bomb.bin.gz", opts);
        CHECK(res.status == ArchiveInspectionStatus::Error);
    }

    SECTION("Blocks compressed tar bomb exceeding max_decompressed_bytes")
    {
        const auto tar_gz = BuildArchiveBytes({{.path = "huge.bin", .content = std::string(1024ULL * 1024ULL, '0')}},
                                              /*_as_tar_gz=*/true);
        const auto file = MakeMemFile("/test/bomb.tar.gz", tar_gz);

        ArchiveInspectionOptions opts;
        opts.max_decompressed_bytes = 32ULL * 1024ULL;
        const auto res = InspectArchiveFile(file, "/test/bomb.tar.gz", opts);
        CHECK((res.status == ArchiveInspectionStatus::Error ||
               (res.status == ArchiveInspectionStatus::Ok && res.truncated)));
    }

    SECTION("Decodes concatenated gzip members transparently")
    {
        // Build an uncompressed tar, split it into two halves, gzip each half, concatenate.
        std::vector<uint8_t> tar_bytes;
        struct archive *arc = archive_write_new();
        REQUIRE(arc != nullptr);
        REQUIRE(archive_write_set_format_pax_restricted(arc) == ARCHIVE_OK);
        const auto write_cb = [](struct archive *, void *_client, const void *_buf, size_t _len) -> la_ssize_t {
            auto *out = static_cast<std::vector<uint8_t> *>(_client);
            const auto *src = static_cast<const uint8_t *>(_buf);
            out->insert(out->end(), src, src + _len);
            return static_cast<la_ssize_t>(_len);
        };
        REQUIRE(archive_write_open(arc, &tar_bytes, nullptr, write_cb, nullptr) == ARCHIVE_OK);
        for( const char *name : {"first.txt", "second.txt"} ) {
            struct archive_entry *e = archive_entry_new();
            archive_entry_set_pathname(e, name);
            archive_entry_set_filetype(e, AE_IFREG);
            archive_entry_set_perm(e, 0644);
            archive_entry_set_size(e, 4);
            REQUIRE(archive_write_header(arc, e) == ARCHIVE_OK);
            REQUIRE(archive_write_data(arc, "data", 4) == 4);
            archive_entry_free(e);
        }
        REQUIRE(archive_write_close(arc) == ARCHIVE_OK);
        REQUIRE(archive_write_free(arc) == ARCHIVE_OK);

        const size_t split = tar_bytes.size() / 2;
        auto part1 = BuildRawGzipBytes(std::string_view{reinterpret_cast<const char *>(tar_bytes.data()), split});
        const auto part2 = BuildRawGzipBytes(
            std::string_view{reinterpret_cast<const char *>(tar_bytes.data() + split), tar_bytes.size() - split});
        part1.insert(part1.end(), part2.begin(), part2.end());

        const auto file = MakeMemFile("/test/concat.tar.gz", part1);
        const auto res = InspectArchiveFile(file, "/test/concat.tar.gz");
        CHECK(res.status == ArchiveInspectionStatus::Ok);
        CHECK(res.format_name == "TAR · GZIP");
        REQUIRE(res.entries.size() == 2);
        CHECK(res.entries[0].path == "first.txt");
        CHECK(res.entries[1].path == "second.txt");
    }

    SECTION("Valid single-frame and concatenated ZSTD/LZ4 succeed while truncated trailing frames fail")
    {
        // Valid single-frame ZSTD ("hello", 18 bytes) and LZ4 ("hello", 24 bytes).
        const std::vector<uint8_t> valid_zst{
            0x28, 0xb5, 0x2f, 0xfd, 0x24, 0x05, 0x29, 0x00, 0x00, 0x68, 0x65, 0x6c, 0x6c, 0x6f, 0xa3, 0x6d, 0x9f, 0x88};
        const std::vector<uint8_t> valid_lz4{0x04, 0x22, 0x4d, 0x18, 0x64, 0x40, 0xa7, 0x05, 0x00, 0x00, 0x80, 0x68,
                                             0x65, 0x6c, 0x6c, 0x6f, 0x00, 0x00, 0x00, 0x00, 0xf9, 0x77, 0x00, 0xfb};

        {
            const auto file = MakeMemFile("/test/hello.txt.zst", valid_zst);
            const auto res = InspectArchiveFile(file, "/test/hello.txt.zst");
            CHECK(res.status == ArchiveInspectionStatus::Ok);
            CHECK(res.format_name == "ZSTD");
            REQUIRE(res.entries.size() == 1);
            CHECK(res.entries[0].path == "hello.txt");
        }
        {
            const auto file = MakeMemFile("/test/hello.txt.lz4", valid_lz4);
            const auto res = InspectArchiveFile(file, "/test/hello.txt.lz4");
            CHECK(res.status == ArchiveInspectionStatus::Ok);
            CHECK(res.format_name == "LZ4");
            REQUIRE(res.entries.size() == 1);
            CHECK(res.entries[0].path == "hello.txt");
        }
        {
            std::vector<uint8_t> concat_zst = valid_zst;
            concat_zst.insert(concat_zst.end(), valid_zst.begin(), valid_zst.end());
            const auto file = MakeMemFile("/test/concat.txt.zst", concat_zst);
            const auto res = InspectArchiveFile(file, "/test/concat.txt.zst");
            CHECK(res.status == ArchiveInspectionStatus::Ok);
            CHECK(res.format_name == "ZSTD");
        }
        {
            std::vector<uint8_t> concat_lz4 = valid_lz4;
            concat_lz4.insert(concat_lz4.end(), valid_lz4.begin(), valid_lz4.end());
            const auto file = MakeMemFile("/test/concat.txt.lz4", concat_lz4);
            const auto res = InspectArchiveFile(file, "/test/concat.txt.lz4");
            CHECK(res.status == ArchiveInspectionStatus::Ok);
            CHECK(res.format_name == "LZ4");
        }
        {
            // Valid frame 1 + truncated 4-byte frame 2 header inside one 16 KiB read chunk.
            std::vector<uint8_t> trunc_zst = valid_zst;
            trunc_zst.insert(trunc_zst.end(), {0x28, 0xb5, 0x2f, 0xfd});
            const auto file = MakeMemFile("/test/trunc.txt.zst", trunc_zst);
            const auto res = InspectArchiveFile(file, "/test/trunc.txt.zst");
            CHECK(res.status != ArchiveInspectionStatus::Ok);
            CHECK(res.status == ArchiveInspectionStatus::NotAnArchive);
        }
        {
            // Valid frame 1 + truncated 4-byte frame 2 header inside one 16 KiB read chunk.
            std::vector<uint8_t> trunc_lz4 = valid_lz4;
            trunc_lz4.insert(trunc_lz4.end(), {0x04, 0x22, 0x4d, 0x18});
            const auto file = MakeMemFile("/test/trunc.txt.lz4", trunc_lz4);
            const auto res = InspectArchiveFile(file, "/test/trunc.txt.lz4");
            CHECK(res.status != ArchiveInspectionStatus::Ok);
            CHECK(res.status == ArchiveInspectionStatus::NotAnArchive);
        }
    }
}

TEST_CASE(PREFIX "Prevalidates XAR zlib TOC and 7-Zip kEncodedHeader fail-closed")
{
    SECTION("Rejects XAR declaring oversized toc_uncomp")
    {
        std::vector<uint8_t> xar{'x', 'a', 'r', '!'};
        AppendBE16(xar, 28);
        AppendBE16(xar, 1);
        AppendBE64(xar, 32);                         // toc_comp
        AppendBE64(xar, 128ULL * 1024ULL * 1024ULL); // toc_uncomp
        xar.resize(60, 0);

        const auto file = MakeMemFile("/test/big_toc.xar", xar);
        ArchiveInspectionOptions opts;
        opts.max_decompressed_bytes = 64ULL * 1024ULL;
        const auto res = InspectArchiveFile(file, "/test/big_toc.xar", opts);
        CHECK(res.status == ArchiveInspectionStatus::Error);
    }

    SECTION("Rejects XAR whose zlib TOC inflates beyond budget despite small declared toc_uncomp")
    {
        const std::vector<uint8_t> toc_plain(256ULL * 1024ULL, ' ');
        const std::vector<uint8_t> toc_z = ZlibCompressBytes(toc_plain);
        std::vector<uint8_t> xar{'x', 'a', 'r', '!'};
        AppendBE16(xar, 28);
        AppendBE16(xar, 1);
        AppendBE64(xar, toc_z.size());
        AppendBE64(xar, 1024); // lying small declared uncompressed length
        xar.resize(28, 0);
        xar.insert(xar.end(), toc_z.begin(), toc_z.end());

        const auto file = MakeMemFile("/test/lying_toc.xar", xar);
        ArchiveInspectionOptions opts;
        opts.max_decompressed_bytes = 32ULL * 1024ULL;
        const auto res = InspectArchiveFile(file, "/test/lying_toc.xar", opts);
        CHECK(res.status == ArchiveInspectionStatus::Error);
    }

    SECTION("Rejects malformed truncated XAR header")
    {
        std::vector<uint8_t> xar{'x', 'a', 'r', '!'};
        AppendBE16(xar, 28);
        AppendBE16(xar, 1);
        AppendBE64(xar, 100);
        AppendBE64(xar, 100);
        xar.resize(32, 0xFF); // corrupt/truncated TOC

        const auto file = MakeMemFile("/test/bad.xar", xar);
        const auto res = InspectArchiveFile(file, "/test/bad.xar");
        CHECK(res.status == ArchiveInspectionStatus::NotAnArchive);
    }

    SECTION("Rejects 7-Zip kEncodedHeader with oversized LZMA2 dictionary or unpack size")
    {
        // Build a synthetic 7-Zip signature header pointing to a kEncodedHeader with LZMA2 dict prop=40 (4 GiB)
        std::vector<uint8_t> encoded_hdr{
            0x17, // kEncodedHeader
            0x07, // kUnpackInfo
            0x0B, // kFolder
            0x01, // numFolders = 1
            0x00, // external = 0
            0x01, // numCoders = 1
            0x21, // flags: id_size=1, has_props=0x20
            0x21, // coder id = LZMA2
            0x01, // props_sz = 1
            40,   // dict prop = 40 (0xFFFFFFFF bytes > 64 MiB limit)
            0x0C, // kCodersUnpackSize
            0x10, // unpack_size = 16
            0x00, // kEnd (UnpackInfo)
            0x00, // kEnd (EncodedHeader)
        };
        std::vector<uint8_t> sevenz{0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00};
        AppendLE64(sevenz, 0);                  // next_hdr_off = 0 (starts right at byte 32)
        AppendLE64(sevenz, encoded_hdr.size()); // next_hdr_size
        sevenz.resize(32, 0);
        sevenz.insert(sevenz.end(), encoded_hdr.begin(), encoded_hdr.end());

        const auto file = MakeMemFile("/test/huge_dict.7z", sevenz);
        const auto res = InspectArchiveFile(file, "/test/huge_dict.7z");
        CHECK(res.status == ArchiveInspectionStatus::Error);
    }

    SECTION("Fails closed on malformed 7-Zip kEncodedHeader")
    {
        std::vector<uint8_t> bad_hdr{0x17, 0xFF}; // unsupported property inside kEncodedHeader
        std::vector<uint8_t> sevenz{0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00};
        AppendLE64(sevenz, 0);
        AppendLE64(sevenz, bad_hdr.size());
        sevenz.resize(32, 0);
        sevenz.insert(sevenz.end(), bad_hdr.begin(), bad_hdr.end());

        const auto file = MakeMemFile("/test/bad_hdr.7z", sevenz);
        const auto res = InspectArchiveFile(file, "/test/bad_hdr.7z");
        CHECK(res.status == ArchiveInspectionStatus::NotAnArchive);
    }
}

TEST_CASE(PREFIX "Enforces path length/depth limits and supports unlimited max_entries == 0")
{
    const auto bytes = BuildArchiveBytes({
        {.path = "ok/a.txt", .content = "1"},
        {.path = "a/b/c/d/e/deep.txt", .content = "2"},
        {.path = "very_long_file_name_exceeding_cap.txt", .content = "3"},
    });
    const auto file = MakeMemFile("/test/limits.zip", bytes);

    ArchiveInspectionOptions strict;
    strict.max_path_depth = 3;
    strict.max_path_bytes = 16;
    const auto bounded = InspectArchiveFile(file, "/test/limits.zip", strict);
    CHECK(bounded.status == ArchiveInspectionStatus::Ok);
    CHECK(bounded.truncated);
    REQUIRE(bounded.entries.size() == 1);
    CHECK(bounded.entries[0].path == "ok/a.txt");

    ArchiveInspectionOptions unlimited;
    unlimited.max_entries = 0;
    const auto all = InspectArchiveFile(file, "/test/limits.zip", unlimited);
    CHECK(all.status == ArchiveInspectionStatus::Ok);
    CHECK_FALSE(all.truncated);
    CHECK(all.entries.size() == 3);
}

TEST_CASE(PREFIX "Streams RAR helper output and terminates producer early at limits")
{
    SECTION("Terminates streaming producer immediately when max_entries is exceeded")
    {
        // Emit 50000 JSON lines; with max_entries=3 inspection must terminate the child quickly.
        const std::string script =
            "i=0; while [ $i -lt 50000 ]; do printf '{\"index\":%d,\"name\":\"f%d.txt\",\"size\":10}\\n' $i $i; "
            "i=$((i+1)); done";
        ArchiveInspectionOptions opts;
        opts.max_entries = 3;

        const auto t0 = std::chrono::steady_clock::now();
        const auto res = detail::InspectRarHelperCommand("/bin/sh", {"-c", script}, opts);
        const auto elapsed = std::chrono::steady_clock::now() - t0;

        REQUIRE(res.has_value());
        CHECK(res->status == ArchiveInspectionStatus::Ok);
        CHECK(res->truncated);
        REQUIRE(res->entries.size() == 3);
        CHECK(res->entries[0].path == "f0.txt");
        CHECK(res->entries[2].path == "f2.txt");
        CHECK(elapsed < std::chrono::seconds{5});
    }

    SECTION("Maps helper exit code 5 to EncryptedHeaders even without valid JSON output")
    {
        const auto res = detail::InspectRarHelperCommand("/bin/sh", {"-c", "echo 'encrypted'; exit 5"}, {});
        REQUIRE(res.has_value());
        CHECK(res->status == ArchiveInspectionStatus::EncryptedHeaders);
        CHECK(res->has_encrypted_entries);
    }

    SECTION("Closes stdout and returns promptly when a broken helper spews invalid output past the pipe buffer")
    {
        const std::string script = "exec /usr/bin/awk 'BEGIN { for (i = 0; i < 4000; ++i) "
                                   "print \"not json garbage line 0123456789abcdef0123456789abcdef\" }'";
        const auto t0 = std::chrono::steady_clock::now();
        const auto res = detail::InspectRarHelperCommand("/bin/sh", {"-c", script}, {});
        const auto elapsed = std::chrono::steady_clock::now() - t0;

        CHECK_FALSE(res.has_value());
        CHECK(elapsed < std::chrono::seconds{2});
    }

    SECTION("Does not stall for 5 seconds when a helper prints invalid output and hangs")
    {
        const auto t0 = std::chrono::steady_clock::now();
        const auto res = detail::InspectRarHelperCommand("/bin/sh", {"-c", "printf 'not json\\n'; exec sleep 30"}, {});
        const auto elapsed = std::chrono::steady_clock::now() - t0;

        CHECK_FALSE(res.has_value());
        CHECK(elapsed < std::chrono::seconds{2});
    }
}

} // namespace ArchiveInspectionTest

#undef PREFIX
