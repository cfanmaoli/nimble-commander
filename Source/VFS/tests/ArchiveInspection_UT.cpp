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
#include <algorithm>
#include <array>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <optional>
#include <string>
#include <string_view>
#include <sys/stat.h>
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

static std::vector<uint8_t> BuildRawBzip2Bytes(const std::string_view _payload)
{
    std::vector<uint8_t> output;
    struct archive *arc = archive_write_new();
    REQUIRE(arc != nullptr);
    REQUIRE(archive_write_add_filter_bzip2(arc) == ARCHIVE_OK);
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

static std::vector<uint8_t> BuildXarBytes(const std::vector<ArchiveSpecEntry> &_entries)
{
    std::vector<uint8_t> output;
    struct archive *arc = archive_write_new();
    REQUIRE(arc != nullptr);
    REQUIRE(archive_write_set_format_xar(arc) == ARCHIVE_OK);
    archive_write_set_bytes_in_last_block(arc, 1);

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
                REQUIRE(archive_write_data(arc, item.content.data(), item.content.size()) ==
                        static_cast<la_ssize_t>(item.content.size()));
            }
        }
        archive_entry_free(e);
    }
    REQUIRE(archive_write_close(arc) == ARCHIVE_OK);
    REQUIRE(archive_write_free(arc) == ARCHIVE_OK);
    return output;
}

static std::vector<uint8_t> Build7zBytes(const std::vector<ArchiveSpecEntry> &_entries)
{
    std::vector<uint8_t> output;
    struct archive *arc = archive_write_new();
    REQUIRE(arc != nullptr);
    REQUIRE(archive_write_set_format_7zip(arc) == ARCHIVE_OK);
    REQUIRE(archive_write_add_filter_none(arc) == ARCHIVE_OK);
    archive_write_set_bytes_in_last_block(arc, 1);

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
                REQUIRE(archive_write_data(arc, item.content.data(), item.content.size()) ==
                        static_cast<la_ssize_t>(item.content.size()));
            }
        }
        archive_entry_free(e);
    }
    REQUIRE(archive_write_close(arc) == ARCHIVE_OK);
    REQUIRE(archive_write_free(arc) == ARCHIVE_OK);
    return output;
}

class CountingSeekableMemFile final : public VFSFile
{
public:
    CountingSeekableMemFile(std::string_view _path, std::vector<uint8_t> _data)
        : VFSFile(_path, VFSHost::DummyHost()), read_counts(_data.size(), 0), m_Data(std::move(_data))
    {
    }

    std::expected<void, nc::Error> Open(unsigned long /*_open_flags*/,
                                        const VFSCancelChecker & /*_cancel_checker*/ = {}) override
    {
        m_Opened = true;
        m_Pos = 0;
        return {};
    }
    bool IsOpened() const override { return m_Opened; }
    std::expected<void, nc::Error> Close() override
    {
        m_Opened = false;
        return {};
    }
    ReadParadigm GetReadParadigm() const override { return ReadParadigm::Random; }
    std::expected<uint64_t, nc::Error> Size() const override { return m_Data.size(); }
    std::expected<uint64_t, nc::Error> Pos() const override { return m_Pos; }
    bool Eof() const override { return !m_Opened || m_Pos >= m_Data.size(); }

    std::expected<size_t, nc::Error> Read(void *_buf, const size_t _size) override
    {
        if( !m_Opened )
            return std::unexpected(nc::Error{nc::Error::POSIX, EINVAL});
        if( _size == 0 || m_Pos >= m_Data.size() )
            return size_t{0};
        const size_t n = std::min(_size, m_Data.size() - m_Pos);
        std::memcpy(_buf, m_Data.data() + m_Pos, n);
        for( size_t i = 0; i < n; ++i )
            ++read_counts[m_Pos + i];
        m_Pos += n;
        return n;
    }

    std::expected<size_t, nc::Error> ReadAt(const off_t _pos, void *_buf, const size_t _size) override
    {
        if( !m_Opened || _pos < 0 || static_cast<size_t>(_pos) > m_Data.size() )
            return std::unexpected(nc::Error{nc::Error::POSIX, EINVAL});
        const auto off = static_cast<size_t>(_pos);
        const size_t n = std::min(_size, m_Data.size() - off);
        if( n > 0 ) {
            std::memcpy(_buf, m_Data.data() + off, n);
            for( size_t i = 0; i < n; ++i )
                ++read_counts[off + i];
        }
        return n;
    }

    std::expected<uint64_t, nc::Error> Seek(const off_t _off, const int _basis) override
    {
        if( !m_Opened )
            return std::unexpected(nc::Error{nc::Error::POSIX, EINVAL});
        off_t target = 0;
        if( _basis == Seek_Set )
            target = _off;
        else if( _basis == Seek_Cur )
            target = static_cast<off_t>(m_Pos) + _off;
        else if( _basis == Seek_End )
            target = static_cast<off_t>(m_Data.size()) + _off;
        else
            return std::unexpected(nc::Error{nc::Error::POSIX, EINVAL});
        if( target < 0 )
            return std::unexpected(nc::Error{nc::Error::POSIX, EINVAL});
        m_Pos = std::min(static_cast<size_t>(target), m_Data.size());
        return m_Pos;
    }

    std::vector<size_t> read_counts;

private:
    std::vector<uint8_t> m_Data;
    size_t m_Pos = 0;
    bool m_Opened = false;
};

class FaultInjectingMemFile final : public VFSFile
{
public:
    FaultInjectingMemFile(std::string_view _path, std::vector<uint8_t> _data)
        : VFSFile(_path, VFSHost::DummyHost()), m_Data(std::move(_data))
    {
    }

    bool fail_initial_seek = false;
    std::optional<uint64_t> fail_seek_target;
    std::optional<uint64_t> fail_read_at_or_after;

    std::expected<void, nc::Error> Open(unsigned long /*_open_flags*/,
                                        const VFSCancelChecker & /*_cancel_checker*/ = {}) override
    {
        m_Opened = true;
        m_Pos = 0;
        return {};
    }
    bool IsOpened() const override { return m_Opened; }
    std::expected<void, nc::Error> Close() override
    {
        m_Opened = false;
        return {};
    }
    ReadParadigm GetReadParadigm() const override { return ReadParadigm::Random; }
    std::expected<uint64_t, nc::Error> Size() const override { return m_Data.size(); }
    std::expected<uint64_t, nc::Error> Pos() const override { return m_Pos; }
    bool Eof() const override { return !m_Opened || m_Pos >= m_Data.size(); }

    std::expected<size_t, nc::Error> Read(void *_buf, const size_t _size) override
    {
        if( !m_Opened )
            return std::unexpected(nc::Error{nc::Error::POSIX, EINVAL});
        if( fail_read_at_or_after && m_Pos >= *fail_read_at_or_after )
            return std::unexpected(nc::Error{nc::Error::POSIX, EIO});
        if( _size == 0 || m_Pos >= m_Data.size() )
            return size_t{0};
        size_t max_len = m_Data.size() - m_Pos;
        if( fail_read_at_or_after && *fail_read_at_or_after > m_Pos )
            max_len = std::min(max_len, static_cast<size_t>(*fail_read_at_or_after - m_Pos));
        const size_t n = std::min(_size, max_len);
        std::memcpy(_buf, m_Data.data() + m_Pos, n);
        m_Pos += n;
        return n;
    }

    std::expected<uint64_t, nc::Error> Seek(const off_t _off, const int _basis) override
    {
        if( !m_Opened )
            return std::unexpected(nc::Error{nc::Error::POSIX, EINVAL});
        if( fail_initial_seek && m_SeekCalls == 0 ) {
            ++m_SeekCalls;
            return std::unexpected(nc::Error{nc::Error::POSIX, EIO});
        }
        ++m_SeekCalls;
        off_t target = 0;
        if( _basis == Seek_Set )
            target = _off;
        else if( _basis == Seek_Cur )
            target = static_cast<off_t>(m_Pos) + _off;
        else if( _basis == Seek_End )
            target = static_cast<off_t>(m_Data.size()) + _off;
        else
            return std::unexpected(nc::Error{nc::Error::POSIX, EINVAL});
        if( target < 0 )
            return std::unexpected(nc::Error{nc::Error::POSIX, EINVAL});
        const auto clamped = std::min(static_cast<size_t>(target), m_Data.size());
        if( fail_seek_target && clamped == *fail_seek_target )
            return std::unexpected(nc::Error{nc::Error::POSIX, EIO});
        m_Pos = clamped;
        return m_Pos;
    }

private:
    std::vector<uint8_t> m_Data;
    size_t m_Pos = 0;
    size_t m_SeekCalls = 0;
    bool m_Opened = false;
};

class DirectoryStatHost final : public nc::vfs::Host
{
public:
    DirectoryStatHost() : Host("/stub/", nullptr, "stub_dir") {}

    std::expected<VFSStat, nc::Error> Stat(std::string_view /*_path*/,
                                           unsigned long /*_flags*/,
                                           const VFSCancelChecker & /*_cancel_checker*/ = {}) override
    {
        VFSStat st;
        st.mode = S_IFDIR | 0755;
        st.size = 4096;
        st.meaning.mode = 1;
        st.meaning.size = 1;
        return st;
    }

    std::expected<std::shared_ptr<VFSFile>, nc::Error>
    CreateFile(std::string_view /*_path*/, const VFSCancelChecker & /*_cancel_checker*/ = {}) override
    {
        ++create_file_calls;
        return std::unexpected(nc::Error{nc::Error::POSIX, EISDIR});
    }

    std::expected<void, nc::Error>
    IterateDirectoryListing(std::string_view /*_path*/,
                            const std::function<bool(const VFSDirEnt &_dirent)> & /*_handler*/) override
    {
        return std::unexpected(nc::Error{nc::Error::POSIX, ENOTSUP});
    }

    std::atomic_int create_file_calls{0};
};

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
    CHECK(GuessArchiveFormatLabel("/a/b.tar.gzip") == "TAR · GZIP");
    CHECK(GuessArchiveFormatLabel("/a/b.tar.bzip2") == "TAR · BZIP2");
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

    SECTION("Rejects 7-Zip kEncodedHeader kCRC bitmask smuggling and grammar violations")
    {
        const auto build_7z_with_encoded_hdr = [](const std::vector<uint8_t> &_encoded_hdr,
                                                  const size_t _packed_prefix_len = 16) {
            std::vector<uint8_t> sevenz{0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00};
            AppendLE64(sevenz, _packed_prefix_len); // next_hdr_off after packed bytes
            AppendLE64(sevenz, _encoded_hdr.size());
            sevenz.resize(32 + _packed_prefix_len, 0);
            sevenz.insert(sevenz.end(), _encoded_hdr.begin(), _encoded_hdr.end());
            return sevenz;
        };

        // 1. Parser differential smuggling attack: num_pack == 1 with kCRC bitmask 0xFF (7 non-zero
        // trailing padding bits). A buggy parser counting all 8 bits would skip 32 bytes (4 real CRC
        // bytes + 28 smuggled bytes hiding a malicious 4 GiB LZMA2-dict kUnpackInfo) and accept the
        // trailing decoy Copy kUnpackInfo, handing the smuggled kUnpackInfo directly to libarchive.
        {
            std::vector<uint8_t> smuggled_hdr{
                0x17, // kEncodedHeader
                0x06, // kPackInfo
                0x00, // pack_pos = 0
                0x01, // num_pack = 1
                0x09, // kSize
                0x10, // pack_size = 16
                0x0A, // kCRC
                0x00, // all_are_defined = 0
                0xFF, // bitmask: bit 7 set + 7 non-zero padding bits!
                // 4 real CRC bytes for stream 0 (libarchive stops skipping CRCs here):
                0x00,
                0x00,
                0x00,
                0x00,
                // 28 smuggled bytes (parsed by libarchive, skipped by buggy 8-bit counter):
                0x00, // kEnd (PackInfo)
                0x07, // kUnpackInfo (malicious!)
                0x0B, // kFolder
                0x01, // numFolders = 1
                0x00, // external = 0
                0x01, // numCoders = 1
                0x21, // flags: id_size=1, has_props=0x20
                0x21, // coder id = LZMA2
                0x01, // props_sz = 1
                40,   // dict prop = 40 (4 GiB)
                0x0C, // kCodersUnpackSize
                0x10, // unpack_size = 16
                0x00, // kEnd (UnpackInfo)
                0x00, // kEnd (EncodedHeader)
                // Pad to 28 smuggled bytes total (14 bytes above + 14 padding bytes):
                0x00,
                0x00,
                0x00,
                0x00,
                0x00,
                0x00,
                0x00,
                0x00,
                0x00,
                0x00,
                0x00,
                0x00,
                0x00,
                0x00,
                // Decoy benign tail that a buggy parser would validate after skipping 32 bytes:
                0x00, // kEnd (PackInfo)
                0x07, // kUnpackInfo (benign Copy)
                0x0B, // kFolder
                0x01,
                0x00,
                0x01,
                0x01,
                0x00, // 1 folder, 1 Copy coder
                0x0C,
                0x10, // kCodersUnpackSize = 16
                0x00, // kEnd (UnpackInfo)
                0x00, // kEnd (EncodedHeader)
            };
            const auto bytes = build_7z_with_encoded_hdr(smuggled_hdr);
            const auto file = MakeMemFile("/test/crc_smuggle.7z", bytes);
            const auto res = InspectArchiveFile(file, "/test/crc_smuggle.7z");
            CHECK(res.status == ArchiveInspectionStatus::NotAnArchive);
        }

        // 2. Non-zero trailing padding bit in kUnpackInfo kCRC bitmask -> fail closed.
        {
            const std::vector<uint8_t> bad_unpack_crc{
                0x17, 0x06, 0x00, 0x01, 0x09, 0x10, 0x00, 0x07, 0x0B, 0x01, 0x00, 0x01,
                0x01, 0x00, 0x0C, 0x10, 0x0A, 0x00, 0x81, 0x00, 0x00, 0x00, 0x00, // trailing bit 0 set for 1 folder
                0x00, 0x00,
            };
            const auto bytes = build_7z_with_encoded_hdr(bad_unpack_crc);
            const auto file = MakeMemFile("/test/unpack_crc_pad.7z", bytes);
            CHECK(InspectArchiveFile(file, "/test/unpack_crc_pad.7z").status == ArchiveInspectionStatus::NotAnArchive);
        }

        // 3. Duplicate kSize, duplicate kUnpackInfo, kCRC before kFolder, duplicate kCRC, reserved coder flags.
        const std::vector<std::vector<uint8_t>> malformed_cases{
            // Duplicate kSize in kPackInfo
            {0x17, 0x06, 0x00, 0x01, 0x09, 0x08, 0x09, 0x08, 0x00, 0x07,
             0x0B, 0x01, 0x00, 0x01, 0x01, 0x00, 0x0C, 0x10, 0x00, 0x00},
            // Duplicate kCRC in kPackInfo
            {0x17, 0x06, 0x00, 0x01, 0x09, 0x10, 0x0A, 0x00, 0x00, 0x0A, 0x00, 0x00,
             0x00, 0x07, 0x0B, 0x01, 0x00, 0x01, 0x01, 0x00, 0x0C, 0x10, 0x00, 0x00},
            // Duplicate kUnpackInfo
            {0x17, 0x06, 0x00, 0x01, 0x09, 0x10, 0x00, 0x07, 0x0B, 0x01, 0x00, 0x01, 0x01, 0x00,
             0x0C, 0x10, 0x00, 0x07, 0x0B, 0x01, 0x00, 0x01, 0x01, 0x00, 0x0C, 0x10, 0x00, 0x00},
            // kCRC before kFolder in kUnpackInfo
            {0x17, 0x06, 0x00, 0x01, 0x09, 0x10, 0x00, 0x07, 0x0A, 0x01,
             0x0B, 0x01, 0x00, 0x01, 0x01, 0x00, 0x0C, 0x10, 0x00, 0x00},
            // Duplicate kCRC in kUnpackInfo
            {0x17, 0x06, 0x00, 0x01, 0x09, 0x10, 0x00, 0x07, 0x0B, 0x01, 0x00, 0x01,
             0x01, 0x00, 0x0C, 0x10, 0x0A, 0x00, 0x00, 0x0A, 0x00, 0x00, 0x00, 0x00},
            // Reserved coder flag bit 0x40
            {0x17,
             0x06,
             0x00,
             0x01,
             0x09,
             0x10,
             0x00,
             0x07,
             0x0B,
             0x01,
             0x00,
             0x01,
             0x41,
             0x00,
             0x0C,
             0x10,
             0x00,
             0x00},
            // Reserved coder flag bit 0x80
            {0x17,
             0x06,
             0x00,
             0x01,
             0x09,
             0x10,
             0x00,
             0x07,
             0x0B,
             0x01,
             0x00,
             0x01,
             0x81,
             0x00,
             0x0C,
             0x10,
             0x00,
             0x00},
        };
        for( const auto &hdr : malformed_cases ) {
            const auto bytes = build_7z_with_encoded_hdr(hdr);
            const auto file = MakeMemFile("/test/grammar_bad.7z", bytes);
            CHECK(InspectArchiveFile(file, "/test/grammar_bad.7z").status == ArchiveInspectionStatus::NotAnArchive);
        }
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

TEST_CASE(PREFIX "Format-gates 7-Zip and XAR, pins metadata once, handles .gzip/.bzip2, EIO, and directories")
{
    SECTION("Rejects SFX-prefixed 7-Zip stubs without entering 7-Zip decoder")
    {
        const auto valid_7z = Build7zBytes({
            {.path = "pkg/alpha.txt", .content = "hello 7z"},
            {.path = "pkg/beta.txt", .content = std::string(128, 'B')},
        });
        REQUIRE(valid_7z.size() >= 32);

        // Plain 7-Zip at offset 0 succeeds via validated 7-Zip path.
        const auto plain_file = MakeMemFile("/test/valid.7z", valid_7z);
        const auto plain_res = InspectArchiveFile(plain_file, "/test/valid.7z");
        CHECK(plain_res.status == ArchiveInspectionStatus::Ok);
        CHECK(plain_res.format_name == "7-Zip");
        CHECK(plain_res.entries.size() == 2);

        // Prepending a 64-byte SFX stub hides the 7-Zip magic from offset 0; format gating must
        // keep 7-Zip disabled so libarchive never scans ahead into an unvalidated 7-Zip header.
        std::vector<uint8_t> sfx_valid(64, 'S');
        sfx_valid.insert(sfx_valid.end(), valid_7z.begin(), valid_7z.end());
        const auto sfx_valid_file = MakeMemFile("/test/sfx_valid.7z", sfx_valid);
        CHECK(InspectArchiveFile(sfx_valid_file, "/test/sfx_valid.7z").status == ArchiveInspectionStatus::NotAnArchive);

        // Prepending a 64-byte stub before a malicious 4 GiB LZMA2-dict 7-Zip kEncodedHeader also
        // returns NotAnArchive without invoking the 7-Zip decoder.
        std::vector<uint8_t> malicious_hdr{
            0x17,
            0x07,
            0x0B,
            0x01,
            0x00,
            0x01,
            0x21,
            0x21,
            0x01,
            40,
            0x0C,
            0x10,
            0x00,
            0x00,
        };
        std::vector<uint8_t> sfx_malicious(64, 'M');
        sfx_malicious.insert(sfx_malicious.end(), {0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0x00, 0x04, 0, 0, 0, 0});
        AppendLE64(sfx_malicious, 0);
        AppendLE64(sfx_malicious, malicious_hdr.size());
        sfx_malicious.resize(64 + 32, 0);
        sfx_malicious.insert(sfx_malicious.end(), malicious_hdr.begin(), malicious_hdr.end());
        const auto sfx_malicious_file = MakeMemFile("/test/sfx_bomb.7z", sfx_malicious);
        CHECK(InspectArchiveFile(sfx_malicious_file, "/test/sfx_bomb.7z").status ==
              ArchiveInspectionStatus::NotAnArchive);
    }

    SECTION("Excludes XAR inside outer-compressed streams (.tgz -> NotAnArchive, .xar.gz -> raw GZIP)")
    {
        const auto xar_bytes = BuildXarBytes({
            {.path = "inner/doc.txt", .content = "xar payload"},
        });
        const auto direct_xar = MakeMemFile("/test/direct.xar", xar_bytes);
        const auto direct_res = InspectArchiveFile(direct_xar, "/test/direct.xar");
        CHECK(direct_res.status == ArchiveInspectionStatus::Ok);
        CHECK(direct_res.format_name == "XAR");
        REQUIRE(direct_res.entries.size() == 1);
        CHECK(direct_res.entries[0].path == "inner/doc.txt");

        const auto gz_xar =
            BuildRawGzipBytes(std::string_view{reinterpret_cast<const char *>(xar_bytes.data()), xar_bytes.size()});

        const auto as_tgz = MakeMemFile("/test/disguised.tgz", gz_xar);
        CHECK(InspectArchiveFile(as_tgz, "/test/disguised.tgz").status == ArchiveInspectionStatus::NotAnArchive);

        const auto as_xar_gz = MakeMemFile("/test/archive.xar.gz", gz_xar);
        const auto raw_res = InspectArchiveFile(as_xar_gz, "/test/archive.xar.gz");
        CHECK(raw_res.status == ArchiveInspectionStatus::Ok);
        CHECK(raw_res.format_name == "GZIP");
        REQUIRE(raw_res.entries.size() == 1);
        CHECK(raw_res.entries[0].path == "archive.xar");

        // Even an outer-gzipped XAR declaring a huge toc_uncomp never enters the XAR decoder.
        std::vector<uint8_t> bomb_xar{'x', 'a', 'r', '!'};
        AppendBE16(bomb_xar, 28);
        AppendBE16(bomb_xar, 1);
        AppendBE64(bomb_xar, 32);
        AppendBE64(bomb_xar, 128ULL * 1024ULL * 1024ULL);
        bomb_xar.resize(60, 0);
        const auto gz_bomb_xar =
            BuildRawGzipBytes(std::string_view{reinterpret_cast<const char *>(bomb_xar.data()), bomb_xar.size()});
        const auto bomb_xar_gz = MakeMemFile("/test/bomb.xar.gz", gz_bomb_xar);
        const auto bomb_raw_res = InspectArchiveFile(bomb_xar_gz, "/test/bomb.xar.gz");
        CHECK(bomb_raw_res.status == ArchiveInspectionStatus::Ok);
        CHECK(bomb_raw_res.format_name == "GZIP");
        REQUIRE(bomb_raw_res.entries.size() == 1);
        CHECK(bomb_raw_res.entries[0].path == "bomb.xar");
    }

    SECTION("Reads seekable XAR header and TOC metadata only once via PinRange")
    {
        const auto xar_bytes = BuildXarBytes({
            {.path = "dir/file1.txt", .content = "payload one"},
            {.path = "dir/file2.txt", .content = "payload two"},
            {.path = "dir/sub/file3.txt", .content = std::string(256, 'X')},
        });
        REQUIRE(xar_bytes.size() >= 28);
        const uint16_t header_size =
            static_cast<uint16_t>((static_cast<uint16_t>(xar_bytes[4]) << 8U) | static_cast<uint16_t>(xar_bytes[5]));
        uint64_t toc_comp = 0;
        for( size_t i = 0; i < 8; ++i )
            toc_comp = (toc_comp << 8U) | static_cast<uint64_t>(xar_bytes[8 + i]);
        const uint64_t metadata_end = static_cast<uint64_t>(header_size) + toc_comp;
        REQUIRE(metadata_end > 64);
        REQUIRE(metadata_end <= xar_bytes.size());

        auto counting_file = std::make_shared<CountingSeekableMemFile>("/test/pinned.xar", xar_bytes);
        REQUIRE(counting_file->Open(VFSFlags::OF_Read));
        const auto res = InspectArchiveFile(counting_file, "/test/pinned.xar");
        CHECK(res.status == ArchiveInspectionStatus::Ok);
        CHECK(res.format_name == "XAR");
        CHECK(res.entries.size() == 3);

        for( uint64_t i = 0; i < metadata_end; ++i )
            CHECK(counting_file->read_counts[static_cast<size_t>(i)] == 1);
    }

    SECTION("Supports standalone .gzip and .bzip2 streaming aliases with stripped entry names")
    {
        const auto gz = BuildRawGzipBytes("plain gzip content");
        {
            const auto file = MakeMemFile("/test/report.txt.gzip", gz);
            const auto res = InspectArchiveFile(file, "/test/report.txt.gzip");
            CHECK(res.status == ArchiveInspectionStatus::Ok);
            CHECK(res.format_name == "GZIP");
            CHECK(res.is_streaming_format);
            REQUIRE(res.entries.size() == 1);
            CHECK(res.entries[0].path == "report.txt");
        }
        {
            const auto file = MakeMemFile("/test/REPORT.TXT.GZIP", gz);
            const auto res = InspectArchiveFile(file, "/test/REPORT.TXT.GZIP");
            CHECK(res.status == ArchiveInspectionStatus::Ok);
            CHECK(res.format_name == "GZIP");
            REQUIRE(res.entries.size() == 1);
            CHECK(res.entries[0].path == "REPORT.TXT");
        }

        const auto bz2 = BuildRawBzip2Bytes("plain bzip2 content");
        {
            const auto file = MakeMemFile("/test/server.log.bzip2", bz2);
            const auto res = InspectArchiveFile(file, "/test/server.log.bzip2");
            CHECK(res.status == ArchiveInspectionStatus::Ok);
            CHECK(res.format_name == "BZIP2");
            CHECK(res.is_streaming_format);
            REQUIRE(res.entries.size() == 1);
            CHECK(res.entries[0].path == "server.log");
        }
        {
            const auto file = MakeMemFile("/test/SERVER.LOG.BZIP2", bz2);
            const auto res = InspectArchiveFile(file, "/test/SERVER.LOG.BZIP2");
            CHECK(res.status == ArchiveInspectionStatus::Ok);
            CHECK(res.format_name == "BZIP2");
            REQUIRE(res.entries.size() == 1);
            CHECK(res.entries[0].path == "SERVER.LOG");
        }
    }

    SECTION("Reports EIO during metadata seek/read as Error while truncated EOF returns NotAnArchive")
    {
        const auto zip_bytes = BuildArchiveBytes({{.path = "a.txt", .content = "hello"}});

        // Initial Seek(0) failure -> Error.
        {
            auto f = std::make_shared<FaultInjectingMemFile>("/test/init_seek_eio.zip", zip_bytes);
            f->fail_initial_seek = true;
            REQUIRE(f->Open(VFSFlags::OF_Read));
            CHECK(InspectArchiveFile(f, "/test/init_seek_eio.zip").status == ArchiveInspectionStatus::Error);
        }

        // Prefix read EIO -> Error.
        {
            auto f = std::make_shared<FaultInjectingMemFile>("/test/prefix_eio.zip", zip_bytes);
            f->fail_read_at_or_after = 0;
            REQUIRE(f->Open(VFSFlags::OF_Read));
            CHECK(InspectArchiveFile(f, "/test/prefix_eio.zip").status == ArchiveInspectionStatus::Error);
        }

        // Mid-XAR TOC read EIO -> Error (not NotAnArchive).
        {
            const auto xar_bytes = BuildXarBytes({
                {.path = "a.txt", .content = "hello xar"},
                {.path = "b.txt", .content = "world xar"},
                {.path = "c.txt", .content = "third entry"},
            });
            REQUIRE(xar_bytes.size() > 64);
            auto f = std::make_shared<FaultInjectingMemFile>("/test/xar_toc_eio.xar", xar_bytes);
            f->fail_read_at_or_after = 64;
            REQUIRE(f->Open(VFSFlags::OF_Read));
            CHECK(InspectArchiveFile(f, "/test/xar_toc_eio.xar").status == ArchiveInspectionStatus::Error);
        }

        // 7-Zip header Seek EIO -> Error (not NotAnArchive).
        {
            std::string incompressible;
            incompressible.reserve(512);
            uint32_t state = 0x12345678U;
            for( size_t i = 0; i < 512; ++i ) {
                state = state * 1664525U + 1013904223U;
                incompressible.push_back(static_cast<char>(state >> 24U));
            }
            const auto sevenz = Build7zBytes({{.path = "a.bin", .content = incompressible}});
            REQUIRE(sevenz.size() >= 32);
            uint64_t next_off = 0;
            for( size_t i = 0; i < 8; ++i )
                next_off |= static_cast<uint64_t>(sevenz[12 + i]) << (8U * i);
            const uint64_t abs_off = 32ULL + next_off;
            REQUIRE(abs_off >= 64);

            auto f = std::make_shared<FaultInjectingMemFile>("/test/7z_seek_eio.7z", sevenz);
            f->fail_seek_target = abs_off;
            REQUIRE(f->Open(VFSFlags::OF_Read));
            CHECK(InspectArchiveFile(f, "/test/7z_seek_eio.7z").status == ArchiveInspectionStatus::Error);
        }

        // Truncated EOF (clean 0-byte read, no EIO) -> NotAnArchive.
        {
            std::vector<uint8_t> truncated(zip_bytes.begin(),
                                           zip_bytes.begin() + std::min<size_t>(16, zip_bytes.size()));
            const auto f = MakeMemFile("/test/truncated.zip", truncated);
            CHECK(InspectArchiveFile(f, "/test/truncated.zip").status == ArchiveInspectionStatus::NotAnArchive);
        }
    }

    SECTION("Short-circuits directory paths with non-zero size to NotAnArchive")
    {
        const auto stub_host = std::make_shared<DirectoryStatHost>();
        const auto stub_res = InspectArchive(stub_host, "/some/folder.zip");
        CHECK(stub_res.status == ArchiveInspectionStatus::NotAnArchive);
        CHECK(stub_host->create_file_calls.load() == 0);

        std::string tmpl = (std::filesystem::temp_directory_path() / "nc-arc-dir-XXXXXX").native();
        std::vector<char> buf(tmpl.begin(), tmpl.end());
        buf.push_back('\0');
        REQUIRE(mkdtemp(buf.data()) != nullptr);
        const std::filesystem::path tmp_dir{buf.data()};
        const auto cleanup = at_scope_end([&] {
            std::error_code ec;
            std::filesystem::remove_all(tmp_dir, ec);
        });
        const auto native_res = InspectArchive(TestEnv().vfs_native, tmp_dir.native());
        CHECK(native_res.status == ArchiveInspectionStatus::NotAnArchive);
    }
}

} // namespace ArchiveInspectionTest

#undef PREFIX
