// Copyright (C) 2019-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "TestEnv.h"
#include <VFS/VFS.h>
#include <VFS/ArcLA.h>
#include <VFS/Native.h>
#include <Base/algo.h>
#include <Utility/TemporaryFileStorageImpl.h>
#include <Utility/PathManip.h>
#include <sys/stat.h>
#include <ftw.h>
#include <fstream>
#include <filesystem>

#define PREFIX "[nc::vfs::easy] "

namespace EasyTests {

static bool Save(const std::string &_filepath, const std::string &_content);

using nc::vfs::easy::CopyDirectoryToTempStorage;
using nc::vfs::easy::CopyFileToTempStorage;
using nc::vfs::easy::VFSEasyCompareFiles;

TEST_CASE(PREFIX "CopyFileToTempStorage works")
{
    const TestDir test_dir;
    auto storage = nc::utility::TemporaryFileStorageImpl{test_dir.directory.native(), "some_prefix"};
    const auto content = "Hello, world!";
    Save(test_dir.directory / "aaa.txt", content);
    const auto host = TestEnv().vfs_native;

    const auto copied_path = CopyFileToTempStorage(test_dir.directory / "aaa.txt", *host, storage);
    REQUIRE(copied_path != std::nullopt);
    CHECK(std::filesystem::path(*copied_path).filename() == "aaa.txt");

    CHECK(VFSEasyCompareFiles((test_dir.directory / "aaa.txt").c_str(), host, (*copied_path).c_str(), host) == 0);
}

TEST_CASE(PREFIX "CopyDirectoryToTempStorage works")
{
    const TestDir test_dir;
    auto storage = nc::utility::TemporaryFileStorageImpl{test_dir.directory.native(), "some_prefix"};
    mkdir((test_dir.directory / "A").c_str(), 0700);
    mkdir((test_dir.directory / "A/B").c_str(), 0700);
    mkdir((test_dir.directory / "A/C").c_str(), 0700);
    const auto content1 = "Hello, world!";
    const auto content2 = "Goodbye, world!";
    Save(test_dir.directory / "A/B/aaa.txt", content1);
    Save(test_dir.directory / "A/C/bbb.txt", content2);
    const auto host = TestEnv().vfs_native;

    const auto copied_path =
        CopyDirectoryToTempStorage(test_dir.directory / "A", *host, std::numeric_limits<uint64_t>::max(), storage);

    REQUIRE(copied_path != std::nullopt);
    CHECK(std::filesystem::path(*copied_path).parent_path().filename() == "A");
    CHECK(VFSEasyCompareFiles(
              (test_dir.directory / "A/B/aaa.txt").c_str(), host, (*copied_path / "B/aaa.txt").c_str(), host) == 0);
    CHECK(VFSEasyCompareFiles(
              (test_dir.directory / "A/C/bbb.txt").c_str(), host, (*copied_path / "C/bbb.txt").c_str(), host) == 0);
}

TEST_CASE(PREFIX "CopyFileToTempStorage enforces streaming max_size and removes partial temp file")
{
    const TestDir test_dir;
    const auto temp_root = test_dir.directory / "tmp_storage";
    mkdir(temp_root.c_str(), 0700);
    auto storage = nc::utility::TemporaryFileStorageImpl{temp_root.native(), "some_prefix"};
    Save(test_dir.directory / "big.txt", std::string(1024, 'x'));
    const auto host = TestEnv().vfs_native;

    const auto rejected = CopyFileToTempStorage(test_dir.directory / "big.txt", *host, storage, {}, 512);
    CHECK(rejected == std::nullopt);

    size_t leftover_files = 0;
    for( const auto &entry : std::filesystem::recursive_directory_iterator(temp_root) )
        if( entry.is_regular_file() )
            ++leftover_files;
    CHECK(leftover_files == 0);
}

TEST_CASE(PREFIX "CopyDirectoryToTempStorage cleans up partial directory on cancellation")
{
    const TestDir test_dir;
    const auto temp_root = test_dir.directory / "tmp_storage";
    mkdir(temp_root.c_str(), 0700);
    auto storage = nc::utility::TemporaryFileStorageImpl{temp_root.native(), "some_prefix"};
    mkdir((test_dir.directory / "Bundle.app").c_str(), 0700);
    Save(test_dir.directory / "Bundle.app/a.txt", "12345");
    Save(test_dir.directory / "Bundle.app/b.txt", "67890");
    const auto host = TestEnv().vfs_native;

    int checks = 0;
    const auto cancelled = CopyDirectoryToTempStorage(
        test_dir.directory / "Bundle.app", *host, uint64_t{1024} * 1024, storage, [&] { return ++checks > 4; });
    CHECK(cancelled == std::nullopt);

    size_t leftover_bundle_dirs = 0;
    for( const auto &entry : std::filesystem::recursive_directory_iterator(temp_root) )
        if( entry.path().filename() == "Bundle.app" )
            ++leftover_bundle_dirs;
    CHECK(leftover_bundle_dirs == 0);
}

TEST_CASE(PREFIX "VFSEasyCopyFile commits Close() on transactional VFS destinations")
{
    struct CommitOnCloseHost final : VFSHost {
        bool close_called = false;
        std::string committed;

        CommitOnCloseHost() : VFSHost("mock", nullptr, "mock") {}

        struct MockFile final : VFSFile {
            CommitOnCloseHost &owner;
            std::string staged;
            bool opened = false;
            MockFile(std::string_view _p, const std::shared_ptr<CommitOnCloseHost> &_h) : VFSFile(_p, _h), owner(*_h) {}
            ~MockFile() override
            {
                // Mimic ArcLA::File: destructor discards uncommitted staged writes!
                staged.clear();
                opened = false;
            }
            std::expected<void, nc::Error> Open(unsigned long /*_open_flags*/,
                                                const VFSCancelChecker & /*_cancel_checker*/) override
            {
                opened = true;
                return {};
            }
            bool IsOpened() const override { return opened; }
            std::expected<void, nc::Error> Close() override
            {
                if( opened ) {
                    owner.close_called = true;
                    owner.committed = std::move(staged);
                    opened = false;
                }
                return {};
            }
            WriteParadigm GetWriteParadigm() const override { return WriteParadigm::Sequential; }
            std::expected<size_t, nc::Error> Write(const void *_buf, size_t _size) override
            {
                staged.append(static_cast<const char *>(_buf), _size);
                return _size;
            }
        };

        std::expected<std::shared_ptr<VFSFile>, nc::Error>
        CreateFile(std::string_view _path, const VFSCancelChecker & /*_cancel_checker*/) override
        {
            return std::make_shared<MockFile>(_path, std::static_pointer_cast<CommitOnCloseHost>(SharedPtr()));
        }
    };

    const TestDir test_dir;
    const auto src_path = test_dir.directory / "src.txt";
    Save(src_path, "transactional-payload");
    const auto native_host = TestEnv().vfs_native;
    const auto dst_host = std::make_shared<CommitOnCloseHost>();

    const auto rc = nc::vfs::easy::VFSEasyCopyFile(src_path.c_str(), native_host, "/dst.txt", dst_host);
    REQUIRE(rc.has_value());
    CHECK(dst_host->close_called);
    CHECK(dst_host->committed == "transactional-payload");
}

static bool Save(const std::string &_filepath, const std::string &_content)
{
    std::ofstream out(_filepath, std::ios::out | std::ios::binary);
    if( !out )
        return false;
    out << _content;
    out.close();
    return true;
}

} // namespace EasyTests

#undef PREFIX
