// Copyright (C) 2019-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "BriefOnDiskStorageImpl.h"
#include <Base/PosixFilesystem.h>
#include "UnitTests_main.h"
#include <cstring>
#include <functional>
#include <string>
#include <vector>

namespace {

using namespace std::string_literals;
using namespace nc::utility;

class FakePosixFilesystem final : public nc::base::PosixFilesystem
{
public:
    std::function<int(char *)> on_mkstemp;
    std::function<ssize_t(int, const void *, size_t)> on_write;
    std::function<int(int)> on_close;
    std::function<int(const char *)> on_unlink;
    std::function<int(const char *, const char *)> on_rename;

    int mkstemp_calls = 0;
    int write_calls = 0;
    int close_calls = 0;
    int unlink_calls = 0;
    int rename_calls = 0;

    int close(int _fd) override
    {
        ++close_calls;
        return on_close ? on_close(_fd) : 0;
    }

    ssize_t write(int _fd, const void *_buf, size_t _nbyte) override
    {
        ++write_calls;
        return on_write ? on_write(_fd, _buf, _nbyte) : static_cast<ssize_t>(_nbyte);
    }

    int unlink(const char *_path) override
    {
        ++unlink_calls;
        return on_unlink ? on_unlink(_path) : 0;
    }

    int rename(const char *_old, const char *_new) override
    {
        ++rename_calls;
        return on_rename ? on_rename(_old, _new) : 0;
    }

    int mkstemp(char *_pattern) override
    {
        ++mkstemp_calls;
        return on_mkstemp ? on_mkstemp(_pattern) : -1;
    }
};

TEST_CASE("BriefOnDiskStorageImpl writes the entire file")
{
    const auto data = std::string{"Hello, World!"};
    const auto expected_pattern = "/temp/dir/prefix.XXXXXX"s;
    const auto fake_path = "/temp/dir/prefix.123456"s;
    const auto fake_fd = 42;

    FakePosixFilesystem fs;
    fs.on_mkstemp = [&](char *p) {
        CHECK(std::string(p) == expected_pattern);
        // NOLINTBEGIN(bugprone-unsafe-functions)
        std::strcpy(p, fake_path.c_str());
        // NOLINTEND(bugprone-unsafe-functions)
        return fake_fd;
    };
    fs.on_write = [&](int fd, const void *buf, size_t nbyte) -> ssize_t {
        CHECK(fd == fake_fd);
        CHECK(nbyte == data.length());
        CHECK(std::string_view(static_cast<const char *>(buf), nbyte) == data);
        return static_cast<ssize_t>(data.length());
    };
    fs.on_close = [&](int fd) {
        CHECK(fd == fake_fd);
        return 0;
    };
    fs.on_unlink = [&](const char *path) {
        CHECK(std::string(path) == fake_path);
        return 0;
    };

    auto storage = BriefOnDiskStorageImpl{"/temp/dir/", "prefix", fs};
    {
        auto placement = storage.Place(data.data(), data.length());
        REQUIRE(placement.has_value());
        CHECK(placement->Path() == fake_path);
    }
    CHECK(fs.mkstemp_calls == 1);
    CHECK(fs.write_calls == 1);
    CHECK(fs.close_calls == 1);
    CHECK(fs.unlink_calls == 1);
}

TEST_CASE("BriefOnDiskStorageImpl renames a temp file when a specific extension is required")
{
    const auto data = std::string{"Hello, World!"};
    const auto expected_pattern = "/temp/dir/prefix.XXXXXX"s;
    const auto expected_rename = "/temp/dir/prefix.XXXXXX.txt"s;
    const auto fake_fd = 42;

    FakePosixFilesystem fs;
    fs.on_mkstemp = [&](char *) { return fake_fd; };
    fs.on_write = [&](int, const void *, size_t) -> ssize_t { return static_cast<ssize_t>(data.length()); };
    fs.on_rename = [&](const char *old_path, const char *new_path) {
        CHECK(std::string(old_path) == expected_pattern);
        CHECK(std::string(new_path) == expected_rename);
        return 0;
    };

    auto storage = BriefOnDiskStorageImpl{"/temp/dir/", "prefix", fs};
    {
        auto placement = storage.PlaceWithExtension(data.data(), data.length(), "txt");
        REQUIRE(placement.has_value());
        CHECK(placement->Path() == expected_rename);
    }
    CHECK(fs.mkstemp_calls == 1);
    CHECK(fs.write_calls == 1);
    CHECK(fs.close_calls == 1);
    CHECK(fs.rename_calls == 1);
    CHECK(fs.unlink_calls == 1);
}

TEST_CASE("BriefOnDiskStorageImpl does as many write()s as needed")
{
    const auto data = std::string{"Hello, World!"};
    const std::vector<ssize_t> chunks = {3, 4, 5, 1};
    size_t chunk_idx = 0;

    FakePosixFilesystem fs;
    fs.on_mkstemp = [](char *) { return 42; };
    fs.on_write = [&](int, const void *, size_t) -> ssize_t {
        REQUIRE(chunk_idx < chunks.size());
        return chunks[chunk_idx++];
    };

    auto storage = BriefOnDiskStorageImpl{"/temp/dir/", "prefix", fs};
    {
        const auto placement = storage.Place(data.data(), data.length());
        REQUIRE(placement.has_value());
    }
    CHECK(fs.mkstemp_calls == 1);
    CHECK(fs.write_calls == 4);
    CHECK(fs.close_calls == 1);
    CHECK(fs.unlink_calls == 1);
}

} // namespace
