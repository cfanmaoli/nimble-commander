// Copyright (C) 2020-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "TestEnv.h"
#include <NativeSpecialDirectories.h>
#include <VFS/AppleDoubleEA.h>
#include <VFS/ColumnarListing.h>
#include <Base/algo.h>
#include "../source/Native/Fetching.h"
#include "../../RoutedIO/source/RoutedIOInterfaces.h"
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <algorithm>
#include <atomic>
#include <filesystem>
#include <fstream>
#include <random>
#include <thread>
#include <unordered_set>

#define PREFIX "VFSNative "

namespace VFSNativeTests {

using namespace nc;
using namespace nc::vfs;
using namespace nc::vfs::native;

static VFSNativeHost &host()
{
    return *TestEnv().vfs_native;
}

static bool ListingHas(const Listing &listing, const std::string &_filename)
{
    return std::ranges::any_of(listing, [&](auto &item) { return item.Filename() == _filename; });
};

static bool ListingHas(const VFSListingPtr &listing, const std::string &_filename)
{
    return ListingHas(*listing, _filename);
};

TEST_CASE(PREFIX "Does produces unified Application directory")
{
    const auto marker_path = "/Applications/__nc_fetch_probe__";
    auto rm_marker = [&] { unlink(marker_path); };
    rm_marker();
    REQUIRE(close(creat(marker_path, 0755)) == 0);
    const auto marker_cleanup = at_scope_end([&] { rm_marker(); });

    std::expected<VFSListingPtr, Error> listing;
    SECTION("No ..")
    {
        listing = FetchUnifiedApplicationsListing(host(), Flags::F_NoDotDot);
    }
    SECTION("With ..")
    {
        listing = FetchUnifiedApplicationsListing(host(), Flags::None);
    }

    REQUIRE(listing);
    REQUIRE(*listing != nullptr);
    REQUIRE((*listing)->IsUniform() == false);
    CHECK(ListingHas(*listing, "..") == false);
    CHECK(ListingHas(*listing, "Mail.app"));
    CHECK(ListingHas(*listing, "__nc_fetch_probe__"));
    CHECK(ListingHas(*listing, "some_meaningless_rubbish_that_nobody_would_every_have") == false);
}

TEST_CASE(PREFIX "FetchUnifiedListing fetches contents from both directories")
{
    const TestDir test_dir_holder;
    const std::string test_dir = test_dir_holder.directory;

    REQUIRE(mkdir((test_dir + "A").c_str(), 0755) == 0);
    REQUIRE(mkdir((test_dir + "B").c_str(), 0755) == 0);
    REQUIRE(close(creat((test_dir + "A/a").c_str(), 0755)) == 0);
    REQUIRE(close(creat((test_dir + "B/b").c_str(), 0755)) == 0);

    const std::expected<VFSListingPtr, Error> listing =
        FetchUnifiedListing(host(), test_dir + "A", test_dir + "B", VFSFlags::None);
    REQUIRE(listing);
    REQUIRE(*listing != nullptr);
    REQUIRE((*listing)->IsUniform() == false);
    CHECK((*listing)->Count() == 2);
    CHECK(ListingHas(*listing, "a"));
    CHECK(ListingHas(*listing, "b"));
}

TEST_CASE(PREFIX "FetchUnifiedListing succeeds when user directory doesn't exist")
{
    const TestDir test_dir_holder;
    const std::string test_dir = test_dir_holder.directory;

    REQUIRE(mkdir((test_dir + "A").c_str(), 0755) == 0);
    REQUIRE(close(creat((test_dir + "A/a").c_str(), 0755)) == 0);

    const std::expected<VFSListingPtr, Error> listing =
        FetchUnifiedListing(host(), test_dir + "A", test_dir + "B", VFSFlags::None);
    REQUIRE(listing);
    REQUIRE(*listing != nullptr);
    REQUIRE((*listing)->IsUniform() == true);
    CHECK((*listing)->Count() == 1);
    CHECK(ListingHas(*listing, "a"));
}

TEST_CASE(PREFIX "Loading tags")
{
    using Color = utility::Tags::Color;

    unsigned char xattr_bytes_green[] = {0x62, 0x70, 0x6c, 0x69, 0x73, 0x74, 0x30, 0x30, 0xa1, 0x01, 0x57, 0x47, 0x72,
                                         0x65, 0x65, 0x6e, 0x0a, 0x32, 0x08, 0x0a, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                                         0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00,
                                         0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x12};
    unsigned char xattr_bytes_blue[] = {0x62, 0x70, 0x6c, 0x69, 0x73, 0x74, 0x30, 0x30, 0xa1, 0x01, 0x56, 0x42, 0x6c,
                                        0x75, 0x65, 0x0a, 0x34, 0x08, 0x0a, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01,
                                        0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00,
                                        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x11};

    const TestDir test_dir_holder;
    const auto test_dir = test_dir_holder.directory;
    REQUIRE(close(creat((test_dir / "1.txt").c_str(), 0755)) == 0);
    REQUIRE(setxattr((test_dir / "1.txt").c_str(),
                     "com.apple.metadata:_kMDItemUserTags",
                     xattr_bytes_green,
                     sizeof(xattr_bytes_green),
                     0,
                     0) == 0);
    REQUIRE(close(creat((test_dir / "2.txt").c_str(), 0755)) == 0);
    REQUIRE(setxattr((test_dir / "2.txt").c_str(),
                     "com.apple.metadata:_kMDItemUserTags",
                     xattr_bytes_blue,
                     sizeof(xattr_bytes_blue),
                     0,
                     0) == 0);

    {
        const std::expected<VFSListingPtr, Error> exp_listing =
            host().FetchDirectoryListing(test_dir.c_str(), Flags::F_NoDotDot | Flags::F_LoadTags);
        REQUIRE(exp_listing);
        REQUIRE(*exp_listing);
        const VFSListing &listing = **exp_listing;
        REQUIRE(listing.Count() == 2);
        REQUIRE(listing.HasTags(0));
        REQUIRE(listing.Tags(0).size() == 1);
        REQUIRE(listing.Tags(0)[0].Label() == (listing.Filename(0) == "1.txt" ? "Green" : "Blue"));
        REQUIRE(listing.Tags(0)[0].Color() == (listing.Filename(0) == "1.txt" ? Color::Green : Color::Blue));
        REQUIRE(listing.HasTags(1));
        REQUIRE(listing.Tags(1).size() == 1);
        REQUIRE(listing.Tags(1)[0].Label() == (listing.Filename(1) == "1.txt" ? "Green" : "Blue"));
        REQUIRE(listing.Tags(1)[0].Color() == (listing.Filename(1) == "1.txt" ? Color::Green : Color::Blue));
    }
    {
        const std::expected<VFSListingPtr, Error> exp_listing =
            host().FetchDirectoryListing(test_dir.c_str(), Flags::F_NoDotDot);
        REQUIRE(exp_listing);
        REQUIRE(*exp_listing);
        const VFSListing &listing = **exp_listing;
        REQUIRE(listing.Count() == 2);
        REQUIRE(!listing.HasTags(0));
        REQUIRE(!listing.HasTags(1));
    }
    {
        const std::expected<VFSListingPtr, Error> exp_listing =
            host().FetchSingleItemListing((test_dir / "1.txt").c_str(), Flags::F_NoDotDot | Flags::F_LoadTags).value();
        REQUIRE(exp_listing);
        REQUIRE(*exp_listing);
        const VFSListing &listing = **exp_listing;
        REQUIRE(listing.Count() == 1);
        REQUIRE(listing.HasTags(0));
        REQUIRE(listing.Tags(0).size() == 1);
        REQUIRE(listing.Tags(0)[0].Label() == "Green");
        REQUIRE(listing.Tags(0)[0].Color() == Color::Green);
    }
    {
        const std::expected<VFSListingPtr, Error> exp_listing =
            host().FetchSingleItemListing((test_dir / "1.txt").c_str(), Flags::F_NoDotDot).value();
        REQUIRE(exp_listing);
        REQUIRE(*exp_listing);
        const VFSListing &listing = **exp_listing;
        REQUIRE(listing.Count() == 1);
        REQUIRE(!listing.HasTags(0));
    }
}

TEST_CASE(PREFIX "FetchUsers")
{
    const std::expected<std::vector<VFSUser>, Error> users = host().FetchUsers();
    REQUIRE(users);
    REQUIRE(std::ranges::contains(users.value(), VFSUser{0, "root", "System Administrator"}));
    REQUIRE(std::ranges::contains(users.value(), VFSUser{1, "daemon", "System Services"}));
}

TEST_CASE(PREFIX "FetchGroups")
{
    const std::expected<std::vector<VFSGroup>, Error> groups = host().FetchGroups();
    REQUIRE(groups);
    REQUIRE(std::ranges::contains(groups.value(), VFSGroup{0, "wheel", "System Group"}));
    REQUIRE(std::ranges::contains(groups.value(), VFSGroup{20, "staff", "Staff"}));
}

TEST_CASE(PREFIX "FetchDirectoryListing reads symlink value and resolves target type")
{
    const TestDir test_dir_holder;
    const std::filesystem::path test_dir = test_dir_holder.directory;

    // Create a regular file with known content
    const std::filesystem::path target_path = test_dir / "file.txt";
    std::ofstream{target_path} << "Hello, world!";

    // Generate 50 random, unique symlink names and create them pointing to the file (relative target)
    std::mt19937 rng(123456);
    const std::string_view alphabet = "abcdefghijklmnopqrstuvwxyz0123456789";
    std::uniform_int_distribution<int> len_dist(6, 16);
    std::uniform_int_distribution<int> ch_dist(0, static_cast<int>(alphabet.length() - 1));

    std::unordered_set<std::string> link_names;
    while( link_names.size() < 50 ) {
        const int len = len_dist(rng);
        std::string name;
        for( int i = 0; i < len; ++i )
            name += alphabet[ch_dist(rng)];
        name += ".lnk";
        if( name == "file.txt" )
            continue; // just in case
        link_names.insert(std::move(name));
    }

    for( const auto &name : link_names )
        REQUIRE_NOTHROW(std::filesystem::create_symlink("file.txt", test_dir / name));

    const auto listing_exp = host().FetchDirectoryListing(test_dir.c_str(), Flags::F_NoDotDot);
    REQUIRE(listing_exp);
    REQUIRE(*listing_exp);
    const VFSListing &listing = **listing_exp;
    REQUIRE(listing.Count() == 1 + link_names.size());

    int idx_file = -1;
    for( unsigned i = 0; i != listing.Count(); ++i )
        if( listing.Filename(i) == "file.txt" ) {
            idx_file = static_cast<int>(i);
            break;
        }
    REQUIRE(idx_file >= 0);

    // Verify the regular file entry
    CHECK(listing.IsReg(idx_file));
    CHECK(!listing.IsSymlink(idx_file));
    CHECK(!listing.HasSymlink(idx_file));
    const uint64_t file_size = listing.Size(idx_file);

    // Verify that all other entries are the generated symlinks and resolve to the target type/size
    for( unsigned i = 0; i != listing.Count(); ++i ) {
        if( static_cast<int>(i) == idx_file )
            continue;
        CHECK(link_names.contains(std::string{listing.Filename(i)}));
        CHECK(listing.IsSymlink(i));
        CHECK(listing.HasSymlink(i));
        CHECK(listing.Symlink(i) == "file.txt");
        CHECK(listing.IsReg(i));
        CHECK(listing.Size(i) == file_size);
    }
}

TEST_CASE(PREFIX "FetchDirectoryListingIncremental delivers the entries in chunks")
{
    const auto root = std::filesystem::temp_directory_path() / "nc_incremental_test";
    std::filesystem::remove_all(root);
    std::filesystem::create_directories(root);
    const auto cleanup = at_scope_end([&] { std::filesystem::remove_all(root); });
    static constexpr int items_count = 5000; // just above the first chunk size
    for( int i = 0; i != items_count; ++i )
        std::ofstream(root / ("i" + std::to_string(i)));

    // Collect the chunks and check that together they describe the same directory listing, in
    // the same order, with the per-item data intact.
    std::vector<std::string> streamed_names;
    std::vector<uint64_t> streamed_sizes;
    size_t chunks_count = 0;
    size_t first_chunk_size = 0;
    const auto result =
        host().FetchDirectoryListingIncremental(root.c_str(), Flags::F_NoDotDot, {}, [&](VFSListingPtr _chunk) {
            if( chunks_count == 0 )
                first_chunk_size = _chunk->Count();
            ++chunks_count;
            for( unsigned i = 0; i != _chunk->Count(); ++i ) {
                streamed_names.emplace_back(_chunk->Filename(i));
                CHECK(_chunk->Host(i) != nullptr);
                CHECK(_chunk->Directory(i) == std::string(root.c_str()) + "/");
                streamed_sizes.emplace_back(_chunk->Size(i));
            }
            return true;
        });
    REQUIRE(result);
    CHECK(chunks_count >= 2);
    CHECK(first_chunk_size <= 4096);
    CHECK(streamed_names.size() == items_count);

    const auto full = host().FetchDirectoryListing(root.c_str(), Flags::F_NoDotDot);
    REQUIRE(full);
    REQUIRE((*full)->Count() == items_count);
    for( unsigned i = 0; i != (*full)->Count(); ++i ) {
        CHECK(streamed_names[i] == (*full)->Filename(i));
        CHECK(streamed_sizes[i] == (*full)->Size(i));
    }
}

TEST_CASE(PREFIX "FetchDirectoryListingIncremental can be cancelled from the handler")
{
    const auto root = std::filesystem::temp_directory_path() / "nc_incremental_cancel_test";
    std::filesystem::remove_all(root);
    std::filesystem::create_directories(root);
    const auto cleanup = at_scope_end([&] { std::filesystem::remove_all(root); });
    for( int i = 0; i != 5000; ++i )
        std::ofstream(root / ("c" + std::to_string(i)));

    size_t chunks_count = 0;
    const auto result =
        host().FetchDirectoryListingIncremental(root.c_str(), Flags::F_NoDotDot, {}, [&](VFSListingPtr) {
            ++chunks_count;
            return false; // stop after the very first chunk
        });
    CHECK(!result);
    CHECK(result.error().Code() == ECANCELED);
    CHECK(chunks_count == 1);
}

TEST_CASE(PREFIX "PosixIOInterfaceRouted tries direct IO first and escalates only on EACCES/EPERM")
{
    class SpyRoutedIO final : public nc::routedio::PosixIOInterfaceRouted
    {
    public:
        SpyRoutedIO() : PosixIOInterfaceRouted(nc::routedio::RoutedIO::Instance()) {}
        int connection_calls = 0;

    protected:
        xpc_connection_t Connection() override
        {
            ++connection_calls;
            return nullptr;
        }
    };

    const auto root = std::filesystem::temp_directory_path() / "nc_routed_io_escalation_test";
    std::filesystem::remove_all(root);
    std::filesystem::create_directories(root);
    const auto cleanup = at_scope_end([&] {
        ::chmod((root / "locked_dir").c_str(), 0700);
        ::chmod((root / "locked_file").c_str(), 0600);
        std::filesystem::remove_all(root);
    });

    const auto file = root / "file.txt";
    {
        std::ofstream out(file);
        out << "hello";
    }

    SpyRoutedIO io;

    // Accessible operations must succeed directly without contacting the privileged helper.
    const int fd = io.open(file.c_str(), O_RDONLY, 0);
    REQUIRE(fd >= 0);
    ::close(fd);
    CHECK(io.connection_calls == 0);

    struct stat st{};
    CHECK(io.stat(file.c_str(), &st) == 0);
    CHECK(io.lstat(file.c_str(), &st) == 0);
    CHECK(io.chmod(file.c_str(), 0644) == 0);
    CHECK(io.chmtime(file.c_str(), st.st_mtime) == 0);
    CHECK(io.connection_calls == 0);

    DIR *const dir = io.opendir(root.c_str());
    REQUIRE(dir != nullptr);
    ::closedir(dir);
    CHECK(io.connection_calls == 0);

    const auto subdir = root / "subdir";
    CHECK(io.mkdir(subdir.c_str(), 0755) == 0);
    CHECK(io.rmdir(subdir.c_str()) == 0);
    const auto link_path = root / "sym";
    CHECK(io.symlink(file.c_str(), link_path.c_str()) == 0);
    char link_buf[PATH_MAX] = {};
    CHECK(io.readlink(link_path.c_str(), link_buf, sizeof(link_buf)) > 0);
    CHECK(io.unlink(link_path.c_str()) == 0);
    CHECK(io.connection_calls == 0);

    // Non-permission errors (ENOENT) must not escalate to the helper and must preserve errno.
    const auto missing = root / "does_not_exist";
    errno = 0;
    CHECK(io.open(missing.c_str(), O_RDONLY, 0) == -1);
    CHECK(errno == ENOENT);
    errno = 0;
    CHECK(io.stat(missing.c_str(), &st) == -1);
    CHECK(errno == ENOENT);
    errno = 0;
    CHECK(io.opendir(missing.c_str()) == nullptr);
    CHECK(errno == ENOENT);
    CHECK(io.connection_calls == 0);

    // Permission errors (EACCES) must escalate to the helper and preserve errno when unavailable.
    if( ::geteuid() != 0 ) {
        const auto locked_file = root / "locked_file";
        {
            std::ofstream out(locked_file);
            out << "secret";
        }
        REQUIRE(::chmod(locked_file.c_str(), 0000) == 0);

        errno = 0;
        CHECK(io.open(locked_file.c_str(), O_RDONLY, 0) == -1);
        CHECK(errno == EACCES);
        CHECK(io.connection_calls == 1);

        const auto locked_dir = root / "locked_dir";
        std::filesystem::create_directories(locked_dir);
        REQUIRE(::chmod(locked_dir.c_str(), 0000) == 0);

        errno = 0;
        CHECK(io.opendir(locked_dir.c_str()) == nullptr);
        CHECK(errno == EACCES);
        CHECK(io.connection_calls == 2);

        const auto inside_locked = locked_dir / "nested";
        errno = 0;
        CHECK(io.stat(inside_locked.c_str(), &st) == -1);
        CHECK(errno == EACCES);
        CHECK(io.connection_calls == 3);

        // Mode 0444 directory: access(dir, R_OK) succeeds, yet child stat() fails with EACCES
        // because X_OK is missing; direct-first routed I/O must still escalate.
        const auto no_exec_dir = root / "no_exec_dir";
        std::filesystem::create_directories(no_exec_dir);
        {
            std::ofstream out(no_exec_dir / "child.txt");
            out << "child";
        }
        const auto restore_no_exec = at_scope_end([&] { ::chmod(no_exec_dir.c_str(), 0700); });
        REQUIRE(::chmod(no_exec_dir.c_str(), 0444) == 0);
        REQUIRE(::access(no_exec_dir.c_str(), R_OK) == 0);

        errno = 0;
        CHECK(io.lstat((no_exec_dir / "child.txt").c_str(), &st) == -1);
        CHECK(errno == EACCES);
        CHECK(io.connection_calls == 4);
    }
}

TEST_CASE(PREFIX "ReadSingleEntryAttributesByPath reports accurate symlink timestamps and errno")
{
    const TestDir test_dir_holder;
    const std::filesystem::path test_dir = test_dir_holder.directory;
    const std::filesystem::path target = test_dir / "target.txt";
    const std::filesystem::path link = test_dir / "link";
    std::ofstream{target} << "data";
    REQUIRE_NOTHROW(std::filesystem::create_symlink("target.txt", link));

    // Give the symlink distinct atime and mtime so chg_time (ctime) and acc_time (atime) cannot
    // be confused with each other or with mod_time (mtime).
    const struct timespec times[2] = {
        {.tv_sec = 1'600'000'000, .tv_nsec = 0}, // atime
        {.tv_sec = 1'700'000'000, .tv_nsec = 0}, // mtime
    };
    REQUIRE(::utimensat(AT_FDCWD, link.c_str(), times, AT_SYMLINK_NOFOLLOW) == 0);

    struct stat expected{};
    REQUIRE(::lstat(link.c_str(), &expected) == 0);
    REQUIRE(expected.st_atimespec.tv_sec == 1'600'000'000);
    REQUIRE(expected.st_mtimespec.tv_sec == 1'700'000'000);
    REQUIRE(expected.st_ctimespec.tv_sec != expected.st_mtimespec.tv_sec);
    REQUIRE(expected.st_ctimespec.tv_sec != expected.st_atimespec.tv_sec);

    Fetching::CallbackParams got{};
    bool called = false;
    const int rc = Fetching::ReadSingleEntryAttributesByPath(
        routedio::RoutedIO::Direct, link.c_str(), [&](const Fetching::CallbackParams &_p) {
            got = _p;
            called = true;
        });
    REQUIRE(rc == 0);
    REQUIRE(called);
    CHECK(got.crt_time == expected.st_birthtimespec.tv_sec);
    CHECK(got.mod_time == expected.st_mtimespec.tv_sec);
    CHECK(got.chg_time == expected.st_ctimespec.tv_sec);
    CHECK(got.acc_time == expected.st_atimespec.tv_sec);

    // Verify LStatByPath returns a positive POSIX errno (not -1) when lstat fails.
    class FailingLStatIO final : public nc::routedio::PosixIOInterfaceNative
    {
    public:
        int open(const char * /*_path*/, int /*_flags*/, int /*_mode*/) noexcept override
        {
            errno = ELOOP;
            return -1;
        }
        int lstat(const char * /*_path*/, struct ::stat * /*_st*/) noexcept override
        {
            errno = EACCES;
            return -1;
        }
    };
    FailingLStatIO failing_io;
    CHECK(Fetching::ReadSingleEntryAttributesByPath(
              failing_io, link.c_str(), [](const Fetching::CallbackParams & /*_p*/) {}) == EACCES);
}

TEST_CASE(PREFIX "FetchDirectoryListingIncremental multi-chunk reuse and early cancellation")
{
    const TestDir test_dir_holder;
    const std::filesystem::path dir = test_dir_holder.directory;
    constexpr int file_count = 4500; // exceeds the 4096 first-chunk threshold
    for( int i = 0; i < file_count; ++i ) {
        const auto p = dir / fmt::format("f_{:05d}.txt", i);
        const int fd = ::open(p.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
        REQUIRE(fd >= 0);
        ::close(fd);
    }

    auto &host = *TestEnv().vfs_native;
    const auto full = host.FetchDirectoryListing(dir.native(), 0);
    REQUIRE(full);
    REQUIRE((*full)->Count() == static_cast<unsigned>(file_count + 1)); // + ".."

    std::vector<VFSListingPtr> chunks;
    const auto stream_rc = host.FetchDirectoryListingIncremental(dir.native(), 0, {}, [&](VFSListingPtr _chunk) {
        REQUIRE(_chunk != nullptr);
        chunks.emplace_back(std::move(_chunk));
        return true;
    });
    REQUIRE(stream_rc);
    REQUIRE(chunks.size() >= 2);
    CHECK(chunks[0]->Count() == 4096);

    VFSListingPtr combined = chunks[0];
    std::vector<VFSListingPtr> tail(chunks.begin() + 1, chunks.end());
    combined = Listing::ProducePatchedListing(*combined, {}, tail);
    REQUIRE(combined != nullptr);
    CHECK(combined->Count() == (*full)->Count());

    std::vector<std::string> streamed_names;
    std::vector<std::string> full_names;
    streamed_names.reserve(combined->Count());
    full_names.reserve((*full)->Count());
    for( unsigned i = 0; i != combined->Count(); ++i ) {
        streamed_names.emplace_back(combined->Filename(i));
        full_names.emplace_back((*full)->Filename(i));
    }
    std::ranges::sort(streamed_names);
    std::ranges::sort(full_names);
    CHECK(streamed_names == full_names);

    // Returning false from the chunk callback must cancel immediately with ECANCELED.
    size_t callbacks = 0;
    const auto cancel_rc = host.FetchDirectoryListingIncremental(dir.native(), 0, {}, [&](VFSListingPtr /*_chunk*/) {
        ++callbacks;
        return false;
    });
    REQUIRE(!cancel_rc);
    CHECK(cancel_rc.error() == Error{Error::POSIX, ECANCELED});
    CHECK(callbacks == 1);
}

TEST_CASE(PREFIX "Large-directory LRU cache hits, catches up on mutations, respects F_ForceRefresh, and evicts")
{
    const TestDir tmp;
    const auto make_dir = [&](const std::string &_name, const int _count) {
        const auto d = tmp.directory / _name;
        REQUIRE(std::filesystem::create_directory(d));
        for( int i = 0; i < _count; ++i ) {
            const auto p = d / fmt::format("item_{:03d}.txt", i);
            const int fd = ::open(p.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
            REQUIRE(fd >= 0);
            ::close(fd);
        }
        return d;
    };

    const auto d1 = make_dir("dir1", 12);
    const auto d2 = make_dir("dir2", 12);
    const auto d3 = make_dir("dir3", 12);

    auto &host = *TestEnv().vfs_native;
    host.ClearDirectoryCache();
    host.SetDirectoryCacheMinEntries(10);
    const auto restore_cache = at_scope_end([&] {
        host.SetDirectoryCacheMinEntries(10'000);
        host.ClearDirectoryCache();
    });

    const auto first = host.FetchDirectoryListing(d1.native(), 0);
    REQUIRE(first);
    REQUIRE((*first)->Count() == 13); // 12 files + ".."

    // Second fetch returns the exact cached listing pointer.
    const auto second = host.FetchDirectoryListing(d1.native(), 0);
    REQUIRE(second);
    CHECK(second->get() == first->get());

    // Incremental streaming also hits the cache and delivers in one chunk.
    std::vector<VFSListingPtr> streamed_chunks;
    const auto stream_hit = host.FetchDirectoryListingIncremental(d1.native(), 0, {}, [&](VFSListingPtr _chunk) {
        streamed_chunks.emplace_back(std::move(_chunk));
        return true;
    });
    REQUIRE(stream_hit);
    REQUIRE(streamed_chunks.size() == 1);
    CHECK(streamed_chunks[0].get() == first->get());

    // Mutating through NativeHost marks the entry dirty and the next fetch patches incrementally.
    REQUIRE(host.Unlink((d1 / "item_000.txt").native()));
    REQUIRE(host.CreateDirectory((d1 / "added_sub").native(), 0755));
    const auto after_mutation = host.FetchDirectoryListing(d1.native(), 0);
    REQUIRE(after_mutation);
    CHECK(after_mutation->get() != first->get());
    CHECK((*after_mutation)->Count() == 13);
    bool found_added = false;
    bool found_deleted = false;
    for( unsigned i = 0; i != (*after_mutation)->Count(); ++i ) {
        const std::string_view fn = (*after_mutation)->Filename(i);
        if( fn == "added_sub" )
            found_added = true;
        if( fn == "item_000.txt" )
            found_deleted = true;
    }
    CHECK(found_added);
    CHECK_FALSE(found_deleted);

    // F_ForceRefresh bypasses and replaces the cached listing.
    const auto forced = host.FetchDirectoryListing(d1.native(), VFSFlags::F_ForceRefresh);
    REQUIRE(forced);
    CHECK(forced->get() != after_mutation->get());

    // LRU capacity is 8: caching d2..d8 keeps d1 cached, and caching a 9th directory evicts d1.
    REQUIRE(host.FetchDirectoryListing(d2.native(), 0));
    REQUIRE(host.FetchDirectoryListing(d3.native(), 0));
    for( int extra = 4; extra <= 8; ++extra ) {
        const auto dx = make_dir(fmt::format("dir{}", extra), 12);
        REQUIRE(host.FetchDirectoryListing(dx.native(), 0));
    }
    // Check d2..d8 filled slots 1..7 alongside d1 (8 total); touch d2..d8 so d1 becomes LRU, then insert dir9.
    REQUIRE(host.FetchDirectoryListing(d2.native(), 0));
    REQUIRE(host.FetchDirectoryListing(d3.native(), 0));
    for( int extra = 4; extra <= 8; ++extra )
        REQUIRE(host.FetchDirectoryListing((tmp.directory / fmt::format("dir{}", extra)).native(), 0));
    const auto d9 = make_dir("dir9", 12);
    REQUIRE(host.FetchDirectoryListing(d9.native(), 0));

    const auto d1_reloaded = host.FetchDirectoryListing(d1.native(), 0);
    REQUIRE(d1_reloaded);
    CHECK(d1_reloaded->get() != forced->get());
}

TEST_CASE(PREFIX "DirectoryCache concurrent readers never observe stale unpatched snapshot")
{
    const TestDir tmp;
    const auto dir = tmp.directory / "concurrent_cache";
    REQUIRE(std::filesystem::create_directory(dir));
    constexpr int kInitialFiles = 40;
    for( int i = 0; i < kInitialFiles; ++i ) {
        const auto p = dir / fmt::format("f_{:03d}.txt", i);
        const int fd = ::open(p.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
        REQUIRE(fd >= 0);
        ::close(fd);
    }

    auto &host = *TestEnv().vfs_native;
    host.ClearDirectoryCache();
    host.SetDirectoryCacheMinEntries(10);
    const auto restore_cache = at_scope_end([&] {
        host.SetDirectoryCacheMinEntries(10'000);
        host.ClearDirectoryCache();
    });

    REQUIRE(host.FetchDirectoryListing(dir.native(), 0));

    constexpr int kRounds = 12;
    constexpr int kReaders = 4;
    for( int round = 0; round < kRounds; ++round ) {
        const std::string removed_name = fmt::format("f_{:03d}.txt", round);
        const std::string added_name = fmt::format("added_{:03d}", round);
        REQUIRE(host.Unlink((dir / removed_name).native()));
        REQUIRE(host.CreateDirectory((dir / added_name).native(), 0755));

        std::atomic<int> ready{0};
        std::atomic<bool> go{false};
        std::array<bool, kReaders> ok{};
        std::vector<std::thread> threads;
        threads.reserve(kReaders);
        for( int t = 0; t < kReaders; ++t ) {
            threads.emplace_back([&, t] {
                ready.fetch_add(1, std::memory_order_release);
                while( !go.load(std::memory_order_acquire) )
                    std::this_thread::yield();
                const auto listing = host.FetchDirectoryListing(dir.native(), 0);
                if( !listing )
                    return;
                bool has_added = false;
                bool has_removed = false;
                for( unsigned i = 0; i != (*listing)->Count(); ++i ) {
                    const std::string_view fn = (*listing)->Filename(i);
                    if( fn == added_name )
                        has_added = true;
                    if( fn == removed_name )
                        has_removed = true;
                }
                ok[t] = has_added && !has_removed;
            });
        }
        while( ready.load(std::memory_order_acquire) != kReaders )
            std::this_thread::yield();
        go.store(true, std::memory_order_release);
        for( auto &th : threads )
            th.join();
        for( int t = 0; t < kReaders; ++t )
            CHECK(ok[t]);
    }
}

TEST_CASE(PREFIX "DirectoryCache tracks CreateFile writes and deduplicates case-only renames")
{
    const TestDir tmp;
    const auto dir = tmp.directory / "cache_case_and_create";
    REQUIRE(std::filesystem::create_directory(dir));
    constexpr int kFiles = 12;
    for( int i = 0; i < kFiles; ++i ) {
        const auto p = dir / fmt::format("item_{:02d}.txt", i);
        const int fd = ::open(p.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
        REQUIRE(fd >= 0);
        ::close(fd);
    }

    auto &host = *TestEnv().vfs_native;
    host.ClearDirectoryCache();
    host.SetDirectoryCacheMinEntries(10);
    const auto restore_cache = at_scope_end([&] {
        host.SetDirectoryCacheMinEntries(10'000);
        host.ClearDirectoryCache();
    });

    const auto initial = host.FetchDirectoryListing(dir.native(), 0);
    REQUIRE(initial);
    REQUIRE((*initial)->Count() == static_cast<unsigned>(kFiles + 1));

    // Creating and writing a file via NativeHost::CreateFile must immediately mark the directory dirty.
    const auto created_path = (dir / "created_via_vfs.bin").native();
    const auto file = host.CreateFile(created_path);
    REQUIRE(file);
    REQUIRE((*file)->Open(VFSFlags::OF_Write | VFSFlags::OF_Create | 0644));
    const std::string payload = "hello_cache";
    REQUIRE((*file)->Write(payload.data(), payload.size()));
    REQUIRE((*file)->Close());

    const auto after_create = host.FetchDirectoryListing(dir.native(), 0);
    REQUIRE(after_create);
    bool found_created = false;
    uint64_t created_size = 0;
    for( unsigned i = 0; i != (*after_create)->Count(); ++i ) {
        if( (*after_create)->Filename(i) == "created_via_vfs.bin" ) {
            found_created = true;
            created_size = (*after_create)->Size(i);
        }
    }
    CHECK(found_created);
    CHECK(created_size == payload.size());

    // On case-insensitive volumes, renaming only the case of an existing file and notifying only
    // the new name (as FSEvents may do) must replace the old entry instead of duplicating it.
    if( ::pathconf(dir.c_str(), _PC_CASE_SENSITIVE) == 0 ) {
        const auto old_p = dir / "item_00.txt";
        const auto new_p = dir / "ITEM_00.TXT";
        REQUIRE(::rename(old_p.c_str(), new_p.c_str()) == 0);
        host.NotifyPathMutated(new_p.native());

        const auto after_case_rename = host.FetchDirectoryListing(dir.native(), 0);
        REQUIRE(after_case_rename);
        int old_case_count = 0;
        int new_case_count = 0;
        for( unsigned i = 0; i != (*after_case_rename)->Count(); ++i ) {
            const std::string_view fn = (*after_case_rename)->Filename(i);
            if( fn == "item_00.txt" )
                ++old_case_count;
            if( fn == "ITEM_00.TXT" )
                ++new_case_count;
        }
        CHECK(old_case_count == 0);
        CHECK(new_case_count == 1);
        CHECK((*after_case_rename)->Count() == (*after_create)->Count());
    }
}

TEST_CASE(PREFIX "ReadDirAttributesStat streams batches with bounded-parallel fstatat and supports cancellation")
{
    const TestDir tmp;
    const auto dir = tmp.directory / "parallel_stat_dir";
    REQUIRE(std::filesystem::create_directory(dir));
    constexpr int kFiles = 200;
    for( int i = 0; i < kFiles; ++i ) {
        const auto p = dir / fmt::format("p_{:04d}.dat", i);
        const int fd = ::open(p.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
        REQUIRE(fd >= 0);
        const std::string payload = fmt::format("payload_{}", i);
        REQUIRE(::write(fd, payload.data(), payload.size()) == static_cast<ssize_t>(payload.size()));
        ::close(fd);
    }
    REQUIRE(std::filesystem::create_directory(dir / "subdir"));
    REQUIRE(::symlink("p_0000.dat", (dir / "link_to_first").c_str()) == 0);

    const int dir_fd = ::open(dir.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    REQUIRE(dir_fd >= 0);
    const auto close_dir = at_scope_end([dir_fd] { ::close(dir_fd); });

    const std::string dir_prefix = dir.native() + "/";
    std::vector<std::string> names;
    size_t fetch_batches = 0;
    bool saw_subdir = false;
    bool saw_symlink = false;
    const int rc = nc::vfs::native::Fetching::ReadDirAttributesStat(
        dir_fd,
        dir_prefix.c_str(),
        [&](const size_t _fetched) {
            ++fetch_batches;
            CHECK(_fetched > 0);
            return true;
        },
        [&](const nc::vfs::native::Fetching::CallbackParams &_p) {
            const std::string_view fn = _p.filename;
            names.emplace_back(fn);
            if( fn == "subdir" ) {
                saw_subdir = true;
                CHECK(S_ISDIR(_p.mode));
                CHECK(_p.size == -1);
            }
            else if( fn == "link_to_first" ) {
                saw_symlink = true;
                CHECK(S_ISLNK(_p.mode));
            }
            else if( fn == "p_0042.dat" ) {
                CHECK(S_ISREG(_p.mode));
                CHECK(_p.size == static_cast<int64_t>(std::string_view{"payload_42"}.size()));
            }
        });
    REQUIRE(rc == 0);
    CHECK(fetch_batches >= 1);
    CHECK(names.size() == static_cast<size_t>(kFiles + 2));
    CHECK(saw_subdir);
    CHECK(saw_symlink);

    // Verify _max_entries caps the number of delivered entries cleanly without overshooting.
    const int capped_fd = ::open(dir.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    REQUIRE(capped_fd >= 0);
    const auto close_capped = at_scope_end([capped_fd] { ::close(capped_fd); });
    size_t capped_count = 0;
    const int capped_rc = nc::vfs::native::Fetching::ReadDirAttributesStat(
        capped_fd,
        dir_prefix.c_str(),
        [](const size_t /*_fetched*/) { return true; },
        [&](const nc::vfs::native::Fetching::CallbackParams & /*_p*/) { ++capped_count; },
        {},
        25);
    CHECK(capped_rc == 0);
    CHECK(capped_count == 25);

    // Verify ReadDirAttributesBulk propagates ENOTSUP and _prefer_helper through PosixIOInterface.
    class SpyBulkIO final : public nc::routedio::PosixIOInterfaceNative
    {
    public:
        bool saw_prefer_helper = false;
        int getattrlistbulk([[maybe_unused]] int _dir_fd,
                            [[maybe_unused]] void *_attr_list,
                            [[maybe_unused]] void *_attr_buf,
                            [[maybe_unused]] size_t _buf_size,
                            [[maybe_unused]] uint64_t _options,
                            const bool _prefer_helper) noexcept override
        {
            saw_prefer_helper = _prefer_helper;
            errno = ENOTSUP;
            return -1;
        }
    };
    SpyBulkIO spy;
    const int bulk_rc = nc::vfs::native::Fetching::ReadDirAttributesBulk(
        spy,
        dir_fd,
        [](size_t /*_fetched*/) { return true; },
        [](const nc::vfs::native::Fetching::CallbackParams & /*_params*/) {},
        0,
        true);
    CHECK(bulk_rc == ENOTSUP);
    CHECK(spy.saw_prefer_helper);
}

TEST_CASE(PREFIX "CalculateDirectorySize sums nested regular files and symlink byte lengths without following links")
{
    const TestDir tmp;
    const auto root = tmp.directory / "calc_size_root";
    const auto outside = tmp.directory / "outside_big.bin";
    REQUIRE(std::filesystem::create_directories(root / "sub1" / "deep"));
    REQUIRE(std::filesystem::create_directories(root / "sub2"));

    {
        std::ofstream out(outside, std::ios::binary);
        out << std::string(4096, 'X');
    }
    {
        std::ofstream f1(root / "a.bin", std::ios::binary);
        f1 << std::string(123, 'a');
    }
    {
        std::ofstream f2(root / "sub1" / "deep" / "b.bin", std::ios::binary);
        f2 << std::string(456, 'b');
    }
    {
        std::ofstream f3(root / "sub2" / "c.bin", std::ios::binary);
        f3 << std::string(789, 'c');
    }
    // Symlink pointing to 4096-byte outside target; only symlink target string length must be counted, never 4096.
    const std::string link_target = "../outside_big.bin";
    REQUIRE(::symlink(link_target.c_str(), (root / "sub1" / "ext_link").c_str()) == 0);
    // Directory symlink pointing back to root must not cause infinite recursion or double-count root.
    REQUIRE(::symlink("..", (root / "sub2" / "loop_dir_link").c_str()) == 0);

    const uint64_t expected_bytes = 123 + 456 + 789 + link_target.size() + 2; // ".." is 2 bytes
    const auto res = host().CalculateDirectorySize(root.native());
    REQUIRE(res);
    CHECK(*res == expected_bytes);

    const auto missing = host().CalculateDirectorySize((tmp.directory / "no_such_dir").native());
    REQUIRE(!missing);
    CHECK(missing.error() == Error{Error::POSIX, ENOENT});

    // Hardlink inside the same subtree must only be counted once.
    REQUIRE(::link((root / "a.bin").c_str(), (root / "sub2" / "a_hardlink.bin").c_str()) == 0);
    const auto with_hardlink = host().CalculateDirectorySize(root.native());
    REQUIRE(with_hardlink);
    CHECK(*with_hardlink == expected_bytes);
}

TEST_CASE(PREFIX "BuildColumnarListing handles exact item budget without false truncation")
{
    const TestDir tmp;
    const auto root = tmp.directory / "columnar_exact";
    REQUIRE(std::filesystem::create_directories(root / "sub"));
    for( int i = 0; i < 4; ++i ) {
        std::ofstream f(root / ("f" + std::to_string(i) + ".txt"));
        f << "x";
    }
    for( int i = 0; i < 3; ++i ) {
        std::ofstream f(root / "sub" / ("s" + std::to_string(i) + ".txt"));
        f << "y";
    }
    // Total entries = 1 dir ("sub") + 4 root files + 3 sub files = 8
    const auto exact = BuildColumnarListing(TestEnv().vfs_native, root.native(), {}, 8, 100, 4, 10.0, {});
    CHECK(exact.items == 8);
    CHECK_FALSE(exact.truncated);
    REQUIRE(exact.listing != nullptr);
    CHECK(exact.listing->Count() == 8);

    const auto capped = BuildColumnarListing(TestEnv().vfs_native, root.native(), {}, 7, 100, 4, 10.0, {});
    CHECK(capped.items == 7);
    CHECK(capped.truncated);

    // Immediate cancellation across multiple workers must return promptly without deadlocking on queue_cv.
    const auto cancelled =
        BuildColumnarListing(TestEnv().vfs_native, root.native(), [] { return true; }, 1000, 100, 4, 10.0, {});
    CHECK(cancelled.listing == nullptr);
}

TEST_CASE(PREFIX "FetchDirectoryListing marks dot-dot as a directory when entering a symlinked directory")
{
    const TestDir tmp;
    const auto target_dir = tmp.directory / "real_target_dir";
    const auto link_dir = tmp.directory / "symlink_dir";
    REQUIRE(std::filesystem::create_directory(target_dir));
    std::ofstream{target_dir / "child.txt"} << "hello";
    REQUIRE_NOTHROW(std::filesystem::create_directory_symlink(target_dir, link_dir));

    struct stat target_st{};
    REQUIRE(::stat(target_dir.c_str(), &target_st) == 0);

    auto &native_host = host();
    const auto check_dot_dot = [&](const VFSListingPtr &_listing) {
        REQUIRE(_listing != nullptr);
        REQUIRE(_listing->Count() == 2); // ".." + "child.txt"
        const auto dotdot = _listing->Item(0);
        CHECK(dotdot.IsDotDot());
        CHECK(dotdot.IsDir());
        CHECK_FALSE(dotdot.IsSymlink());
        CHECK(dotdot.UnixType() == DT_DIR);
        CHECK(dotdot.Size() == std::numeric_limits<uint64_t>::max());
        CHECK(dotdot.Inode() == target_st.st_ino);
    };

    // Both without and with a trailing slash, ".." must describe the target directory rather than the symlink.
    const auto no_slash = native_host.FetchDirectoryListing(link_dir.native(), 0);
    REQUIRE(no_slash);
    check_dot_dot(*no_slash);

    const auto with_slash = native_host.FetchDirectoryListing(link_dir.native() + "/", 0);
    REQUIRE(with_slash);
    check_dot_dot(*with_slash);

    // Incremental delivery must match.
    VFSListingPtr streamed;
    const auto stream_rc =
        native_host.FetchDirectoryListingIncremental(link_dir.native(), 0, {}, [&](VFSListingPtr _chunk) {
            streamed = std::move(_chunk);
            return true;
        });
    REQUIRE(stream_rc);
    check_dot_dot(streamed);
}

TEST_CASE(PREFIX "NativeFile::Open handles regular st_size, symlinks, OF_ShLock, OF_Append, OF_Directory, and FIFO")
{
    const TestDir tmp;
    const auto reg_path = tmp.directory / "regular.bin";
    const auto sym_path = tmp.directory / "link_to_reg";
    const auto fifo_path = tmp.directory / "test.fifo";
    const std::string payload = "Hello NativeFile::Open fast stat path!";
    {
        std::ofstream out(reg_path, std::ios::binary);
        out << payload;
    }
    REQUIRE(::symlink(reg_path.c_str(), sym_path.c_str()) == 0);
    REQUIRE(::mkfifo(fifo_path.c_str(), 0600) == 0);

    // 1. Plain regular file OF_Read (skips VolumeFromPath and reuses fstat st_size).
    {
        const auto f = host().CreateFile(reg_path.native()).value();
        REQUIRE(f->Open(VFSFlags::OF_Read));
        CHECK(f->Size().value() == payload.size());
        CHECK(f->Pos().value() == 0);
        const auto bytes = f->ReadFile();
        REQUIRE(bytes);
        CHECK(std::string_view{reinterpret_cast<const char *>(bytes->data()), bytes->size()} == payload);
        REQUIRE(f->Close());
    }

    // 2. OF_ShLock on regular file and symlink to regular file.
    {
        const auto f1 = host().CreateFile(reg_path.native()).value();
        REQUIRE(f1->Open(VFSFlags::OF_Read | VFSFlags::OF_ShLock));
        CHECK(f1->Size().value() == payload.size());

        const auto f2 = host().CreateFile(sym_path.native()).value();
        REQUIRE(f2->Open(VFSFlags::OF_Read | VFSFlags::OF_ShLock));
        CHECK(f2->Size().value() == payload.size());
        const auto bytes = f2->ReadFile();
        REQUIRE(bytes);
        CHECK(std::string_view{reinterpret_cast<const char *>(bytes->data()), bytes->size()} == payload);
        REQUIRE(f2->Close());
        REQUIRE(f1->Close());
    }

    // 3. OF_Append positions at EOF and appends cleanly.
    {
        const auto f = host().CreateFile(reg_path.native()).value();
        REQUIRE(f->Open(VFSFlags::OF_Read | VFSFlags::OF_Write | VFSFlags::OF_Append));
        CHECK(f->Size().value() == payload.size());
        CHECK(f->Pos().value() == payload.size());
        const std::string suffix = "_APPEND";
        REQUIRE(f->Write(suffix.data(), suffix.size()).value() == suffix.size());
        CHECK(f->Size().value() == payload.size() + suffix.size());
        REQUIRE(f->Close());

        const auto verify = host().CreateFile(reg_path.native()).value();
        REQUIRE(verify->Open(VFSFlags::OF_Read));
        const auto bytes = verify->ReadFile();
        REQUIRE(bytes);
        CHECK(std::string_view{reinterpret_cast<const char *>(bytes->data()), bytes->size()} == payload + suffix);
        REQUIRE(verify->Close());
    }

    // 4. OF_Directory reports Size() == 0.
    {
        const auto d = host().CreateFile(tmp.directory.native()).value();
        REQUIRE(d->Open(VFSFlags::OF_Read | VFSFlags::OF_Directory));
        CHECK(d->Size().value() == 0);
        REQUIRE(d->Close());
    }

    // 5. FIFO opened with OF_Read must NOT block (O_NONBLOCK protection preserved) and must fall back
    //    past S_ISREG st_size reuse cleanly.
    {
        const auto fifo = host().CreateFile(fifo_path.native()).value();
        REQUIRE(fifo->Open(VFSFlags::OF_Read));
        REQUIRE(fifo->Close());
    }
}

TEST_CASE(PREFIX
          "AppleDoubleEA single-shot stack-buffered flistxattr/fgetxattr handles small, empty, large, and many EAs")
{
    const TestDir tmp;

    // File with no xattrs returns empty AppleDouble buffer.
    const auto clean_path = tmp.directory / "clean.txt";
    {
        std::ofstream out(clean_path);
        out << "no xattrs";
    }
    {
        const auto f = host().CreateFile(clean_path.native()).value();
        REQUIRE(f->Open(VFSFlags::OF_Read));
        const auto ad = BuildAppleDoubleFromEA(*f);
        CHECK(ad.empty());
        REQUIRE(f->Close());
    }

    // File with FinderInfo, small EA, 0-byte EA, and large (>4KiB ERANGE) EA round-trips cleanly.
    const auto rich_path = tmp.directory / "rich.txt";
    {
        std::ofstream out(rich_path);
        out << "rich xattrs";
    }
    uint8_t finfo[32] = {};
    finfo[0] = 'T';
    finfo[1] = 'E';
    finfo[2] = 'X';
    finfo[3] = 'T';
    finfo[9] = 0x08;
    const std::string small_val = "small_value_123";
    const std::string large_val(12000, 'L'); // > 4096 stack buffer -> exercises ERANGE retry
    REQUIRE(::setxattr(rich_path.c_str(), "com.apple.FinderInfo", finfo, sizeof(finfo), 0, 0) == 0);
    REQUIRE(::setxattr(rich_path.c_str(), "user.nc.small", small_val.data(), small_val.size(), 0, 0) == 0);
    REQUIRE(::setxattr(rich_path.c_str(), "user.nc.empty", "", 0, 0, 0) == 0);
    REQUIRE(::setxattr(rich_path.c_str(), "user.nc.large", large_val.data(), large_val.size(), 0, 0) == 0);

    {
        const auto f = host().CreateFile(rich_path.native()).value();
        REQUIRE(f->Open(VFSFlags::OF_Read));
        CHECK(f->XAttrCount() == 4);
        const auto ad = BuildAppleDoubleFromEA(*f);
        REQUIRE(!ad.empty());
        const auto parsed = ExtractEAFromAppleDouble(ad.data(), ad.size());
        REQUIRE(parsed.size() == 4);

        auto find_ea = [&](const std::string_view _name) -> const AppleDoubleEA * {
            for( const auto &e : parsed )
                if( std::string_view{e.name, e.name_len} == _name )
                    return &e;
            return nullptr;
        };
        const auto *got_finfo = find_ea("com.apple.FinderInfo");
        REQUIRE(got_finfo != nullptr);
        CHECK(got_finfo->data_sz == 32);
        CHECK(std::memcmp(got_finfo->data, finfo, 32) == 0);

        const auto *got_small = find_ea("user.nc.small");
        REQUIRE(got_small != nullptr);
        CHECK(std::string_view{static_cast<const char *>(got_small->data), got_small->data_sz} == small_val);

        const auto *got_empty = find_ea("user.nc.empty");
        REQUIRE(got_empty != nullptr);
        CHECK(got_empty->data_sz == 0);

        const auto *got_large = find_ea("user.nc.large");
        REQUIRE(got_large != nullptr);
        CHECK(std::string_view{static_cast<const char *>(got_large->data), got_large->data_sz} == large_val);
        REQUIRE(f->Close());
    }

    // File with >4 KiB total xattr name list exercises flistxattr ERANGE heap growth path.
    const auto many_path = tmp.directory / "many_xattrs.txt";
    {
        std::ofstream out(many_path);
        out << "many";
    }
    constexpr int kManyCount = 120; // ~120 * 44 bytes = > 5 KiB > 4096 stack buffer
    for( int i = 0; i < kManyCount; ++i ) {
        const std::string name = fmt::format("user.nc.long_extended_attribute_name_{:04d}", i);
        const std::string val = fmt::format("v{}", i);
        REQUIRE(::setxattr(many_path.c_str(), name.c_str(), val.data(), val.size(), 0, 0) == 0);
    }
    {
        const auto f = host().CreateFile(many_path.native()).value();
        REQUIRE(f->Open(VFSFlags::OF_Read));
        CHECK(f->XAttrCount() == static_cast<unsigned>(kManyCount));
        const auto ad = BuildAppleDoubleFromEA(*f);
        REQUIRE(!ad.empty());
        const auto parsed = ExtractEAFromAppleDouble(ad.data(), ad.size());
        CHECK(parsed.size() == static_cast<size_t>(kManyCount));
        REQUIRE(f->Close());
    }
}

TEST_CASE(PREFIX "Fetching surfaces EF_NO_XATTRS conservatively through Listing and ListingItem")
{
    const TestDir tmp;
    const auto plain = tmp.directory / "plain.txt";
    const auto with_ea = tmp.directory / "with_ea.txt";
    const auto sym_to_ea = tmp.directory / "sym_to_ea";
    {
        std::ofstream(plain) << "plain";
        std::ofstream(with_ea) << "with_ea";
    }
    REQUIRE(::setxattr(with_ea.c_str(), "user.nc.test", "1", 1, 0, 0) == 0);
    REQUIRE(::symlink(with_ea.c_str(), sym_to_ea.c_str()) == 0);

    // Probe whether this volume reports EF_NO_XATTRS (APFS does; other FS may conservatively leave it 0).
    Fetching::CallbackParams plain_params{};
    REQUIRE(Fetching::ReadSingleEntryAttributesByPath(
                routedio::RoutedIO::Direct, plain.native(), [&](const Fetching::CallbackParams &_p) {
                    plain_params = _p;
                }) == 0);
    CHECK(plain_params.size == 5);
    const bool volume_reports_no_xattrs = plain_params.no_xattrs;

    Fetching::CallbackParams ea_params{};
    REQUIRE(Fetching::ReadSingleEntryAttributesByPath(
                routedio::RoutedIO::Direct, with_ea.native(), [&](const Fetching::CallbackParams &_p) {
                    ea_params = _p;
                }) == 0);
    CHECK_FALSE(ea_params.no_xattrs);

    const auto listing_exp = host().FetchDirectoryListing(tmp.directory.native(), VFSFlags::F_NoDotDot);
    REQUIRE(listing_exp);
    const VFSListing &listing = **listing_exp;
    REQUIRE(listing.Count() == 3);
    for( unsigned i = 0; i != listing.Count(); ++i ) {
        const auto item = listing.Item(i);
        if( item.Filename() == "plain.txt" ) {
            CHECK(item.HasNoXAttrs() == volume_reports_no_xattrs);
        }
        else if( item.Filename() == "with_ea.txt" ) {
            CHECK_FALSE(item.HasNoXAttrs());
        }
        else if( item.Filename() == "sym_to_ea" ) {
            // Symlink must stay conservative (false) so target xattrs are never skipped.
            CHECK_FALSE(item.HasNoXAttrs());
        }
    }

    const auto single_plain = host().FetchSingleItemListing(plain.native(), 0);
    REQUIRE(single_plain);
    CHECK((*single_plain)->HasNoXAttrs(0) == volume_reports_no_xattrs);

    const auto single_ea = host().FetchSingleItemListing(with_ea.native(), 0);
    REQUIRE(single_ea);
    CHECK_FALSE((*single_ea)->HasNoXAttrs(0));
}

TEST_CASE(PREFIX "DirectoryCache case-insensitive dirty scan works for >4 dirty names and non-ASCII")
{
    const TestDir tmp;
    const auto dir = tmp.directory / "cache_many_dirty";
    REQUIRE(std::filesystem::create_directory(dir));
    constexpr int kFiles = 20;
    for( int i = 0; i < kFiles; ++i ) {
        const auto p = dir / fmt::format("File_{:02d}.txt", i);
        std::ofstream(p) << "seed";
    }
    std::ofstream(dir / "Привет.txt") << "ru";

    auto &native_host = host();
    native_host.ClearDirectoryCache();
    native_host.SetDirectoryCacheMinEntries(10);
    const auto restore = at_scope_end([&] {
        native_host.SetDirectoryCacheMinEntries(10'000);
        native_host.ClearDirectoryCache();
    });

    const auto base = native_host.FetchDirectoryListing(dir.native(), 0);
    REQUIRE(base);
    REQUIRE((*base)->Count() == static_cast<unsigned>(kFiles + 2)); // + ".." + "Привет.txt"

    // Mutate 7 distinct ASCII entries (>4 threshold -> exercises transparent hash set) + non-ASCII entry.
    for( int i = 0; i < 7; ++i ) {
        const auto p = dir / fmt::format("File_{:02d}.txt", i);
        if( i < 4 ) {
            REQUIRE(native_host.Unlink(p.native()));
        }
        else {
            std::ofstream(p) << "updated_payload";
            native_host.NotifyPathMutated((dir / fmt::format("file_{:02d}.TXT", i)).native());
        }
    }
    REQUIRE(native_host.Unlink((dir / "Привет.txt").native()));

    const auto patched = native_host.FetchDirectoryListing(dir.native(), 0);
    REQUIRE(patched);
    CHECK((*patched)->Count() == static_cast<unsigned>(kFiles + 2 - 5));
    CHECK_FALSE(ListingHas(*patched, "Привет.txt"));
    CHECK_FALSE(ListingHas(*patched, "File_00.txt"));
    CHECK(ListingHas(*patched, "File_05.txt"));
    for( unsigned i = 0; i != (*patched)->Count(); ++i ) {
        if( (*patched)->Filename(i) == "File_05.txt" )
            CHECK((*patched)->Size(i) == std::string_view{"updated_payload"}.size());
    }
}

TEST_CASE(PREFIX "CalculateDirectorySize handles single-subdir chains, multi-branch trees, and cancellation")
{
    const TestDir tmp;

    // 1. Single top-level subdir with deep single-child chain (0 extra threads, local descent).
    const auto chain_root = tmp.directory / "chain";
    const auto deep = chain_root / "a" / "b" / "c" / "d";
    REQUIRE(std::filesystem::create_directories(deep));
    std::ofstream(chain_root / "a" / "f1.bin", std::ios::binary) << std::string(111, '1');
    std::ofstream(deep / "f2.bin", std::ios::binary) << std::string(222, '2');
    const auto chain_sz = host().CalculateDirectorySize(chain_root.native());
    REQUIRE(chain_sz);
    CHECK(*chain_sz == 333);

    // 2. Wide multi-branch tree with cross-branch hardlinks and many files per dir.
    const auto wide_root = tmp.directory / "wide";
    REQUIRE(std::filesystem::create_directory(wide_root));
    uint64_t expected = 0;
    const auto shared_src = wide_root / "shared.bin";
    std::ofstream(shared_src, std::ios::binary) << std::string(500, 'S');
    expected += 500;
    for( int b = 0; b < 10; ++b ) {
        const auto sub = wide_root / fmt::format("branch_{:02d}", b);
        REQUIRE(std::filesystem::create_directory(sub));
        for( int f = 0; f < 15; ++f ) {
            const size_t len = (static_cast<size_t>(b) + 1) * 10 + static_cast<size_t>(f);
            std::ofstream(sub / fmt::format("f_{:02d}.dat", f), std::ios::binary) << std::string(len, 'x');
            expected += len;
        }
        // Hardlink to shared.bin in every branch; must be counted only once globally.
        REQUIRE(::link(shared_src.c_str(), (sub / "hard_shared.bin").c_str()) == 0);
    }
    const auto wide_sz = host().CalculateDirectorySize(wide_root.native());
    REQUIRE(wide_sz);
    CHECK(*wide_sz == expected);

    // 3. Cancellation returns ECANCELED immediately.
    const auto cancelled = host().CalculateDirectorySize(wide_root.native(), [] { return true; });
    REQUIRE(!cancelled);
    CHECK(cancelled.error() == Error{Error::POSIX, ECANCELED});
}

TEST_CASE(PREFIX "BuildColumnarListing batched item claim is deterministic at exact fit above 256 items")
{
    const TestDir tmp;
    const auto root = tmp.directory / "columnar_batched";
    REQUIRE(std::filesystem::create_directory(root));

    constexpr size_t kSubdirs = 20;
    constexpr size_t kFilesPerDir = 18;
    for( size_t d = 0; d < kSubdirs; ++d ) {
        const auto sub = root / fmt::format("sub_{:02d}", d);
        REQUIRE(std::filesystem::create_directory(sub));
        for( size_t f = 0; f < kFilesPerDir; ++f )
            std::ofstream(sub / fmt::format("file_{:02d}.txt", f)) << "data";
    }
    // Total = 20 dirs + 20 * 18 files = 380 items (> 256 batch size).
    constexpr size_t kTotal = kSubdirs + kSubdirs * kFilesPerDir;

    for( int run = 0; run < 5; ++run ) {
        const auto exact = BuildColumnarListing(TestEnv().vfs_native, root.native(), {}, kTotal, 1000, 8, 10.0, {});
        REQUIRE(exact.listing != nullptr);
        CHECK(exact.items == kTotal);
        CHECK(exact.listing->Count() == kTotal);
        CHECK_FALSE(exact.truncated);
        CHECK_FALSE(exact.listing->HasCommonDirectory());
    }

    const auto one_less = BuildColumnarListing(TestEnv().vfs_native, root.native(), {}, kTotal - 1, 1000, 8, 10.0, {});
    REQUIRE(one_less.listing != nullptr);
    CHECK(one_less.items == kTotal - 1);
    CHECK(one_less.listing->Count() == kTotal - 1);
    CHECK(one_less.truncated);
}

TEST_CASE(PREFIX "BuildAppleDoubleFromEA drops failed EAs and clamps shrunk values without uninitialized reads")
{
    class FlakyXAttrFile final : public VFSFile
    {
    public:
        FlakyXAttrFile() : VFSFile("/flaky", VFSHost::DummyHost()) {}
        void XAttrIterateNames(const XAttrIterateNamesCallback &_handler) const override
        {
            if( !_handler("com.nc.vanished") )
                return;
            if( !_handler("com.nc.shrunk") )
                return;
            _handler("com.nc.good");
        }
        std::expected<size_t, Error>
        XAttrGet(const std::string_view _name, void *_buffer, const size_t _buf_size) const override
        {
            if( _name == "com.nc.vanished" ) {
                if( _buffer == nullptr )
                    return size_t{64};
                return std::unexpected(Error{Error::POSIX, ENOATTR});
            }
            if( _name == "com.nc.shrunk" ) {
                if( _buffer == nullptr )
                    return size_t{32};
                const std::string_view actual = "tiny";
                const size_t n = std::min(_buf_size, actual.size());
                std::memcpy(_buffer, actual.data(), n);
                return n;
            }
            if( _name == "com.nc.good" ) {
                const std::string_view actual = "valid-payload";
                if( _buffer == nullptr )
                    return actual.size();
                const size_t n = std::min(_buf_size, actual.size());
                std::memcpy(_buffer, actual.data(), n);
                return n;
            }
            return std::unexpected(Error{Error::POSIX, ENOATTR});
        }
    };

    FlakyXAttrFile flaky;
    const auto ad = BuildAppleDoubleFromEA(flaky);
    REQUIRE_FALSE(ad.empty());
    const auto parsed = ExtractEAFromAppleDouble(ad.data(), ad.size());
    REQUIRE(parsed.size() == 2);
    for( const auto &ea : parsed ) {
        const std::string_view name{ea.name, ea.name_len};
        const std::string_view val{static_cast<const char *>(ea.data), ea.data_sz};
        CHECK(name != "com.nc.vanished");
        if( name == "com.nc.shrunk" )
            CHECK(val == "tiny");
        else if( name == "com.nc.good" )
            CHECK(val == "valid-payload");
        else
            FAIL("Unexpected EA name: " << name);
    }
}

TEST_CASE(PREFIX "DirectoryCache replaces non-ASCII file with new inode without leaving duplicates")
{
    const TestDir tmp;
    const auto dir = tmp.directory / "cache_non_ascii_replace";
    REQUIRE(std::filesystem::create_directory(dir));
    if( ::pathconf(dir.c_str(), _PC_CASE_SENSITIVE) != 0 )
        return; // Case-insensitive APFS/HFS+ specific regression test

    for( int i = 0; i < 12; ++i )
        std::ofstream(dir / fmt::format("pad_{:02d}.txt", i)) << "pad";
    std::ofstream(dir / "Café.txt") << "v1";

    auto &native_host = host();
    native_host.ClearDirectoryCache();
    native_host.SetDirectoryCacheMinEntries(10);
    const auto restore = at_scope_end([&] {
        native_host.SetDirectoryCacheMinEntries(10'000);
        native_host.ClearDirectoryCache();
    });

    const auto base = native_host.FetchDirectoryListing(dir.native(), 0);
    REQUIRE(base);

    // Atomically replace Café.txt with a brand-new inode and notify with different case ("café.txt").
    const auto staging = dir / "staging_tmp";
    std::ofstream(staging) << "v2_replaced_payload";
    REQUIRE(::rename(staging.c_str(), (dir / "CAFÉ.txt").c_str()) == 0);
    native_host.NotifyPathMutated((dir / "café.txt").native());

    const auto patched = native_host.FetchDirectoryListing(dir.native(), 0);
    REQUIRE(patched);
    int cafe_matches = 0;
    for( unsigned i = 0; i != (*patched)->Count(); ++i ) {
        const std::string_view fn = (*patched)->Filename(i);
        if( fn == "Café.txt" || fn == "CAFÉ.txt" || fn == "café.txt" ) {
            ++cafe_matches;
            CHECK((*patched)->Size(i) == std::string_view{"v2_replaced_payload"}.size());
        }
    }
    CHECK(cafe_matches == 1);
}

TEST_CASE(PREFIX "NativeHost::Rename invalidates cached subdirectories under renamed parent")
{
    const TestDir tmp;
    const auto dir_a = tmp.directory / "parent_a";
    const auto dir_a_sub = dir_a / "sub";
    const auto dir_b = tmp.directory / "parent_b";
    const auto dir_c = tmp.directory / "parent_c";
    const auto dir_c_sub = dir_c / "sub";
    REQUIRE(std::filesystem::create_directories(dir_a_sub));
    REQUIRE(std::filesystem::create_directories(dir_c_sub));

    for( int i = 0; i < 12; ++i ) {
        std::ofstream(dir_a_sub / fmt::format("old_{:02d}.txt", i)) << "old";
        std::ofstream(dir_c_sub / fmt::format("new_{:02d}.txt", i)) << "new";
    }

    auto &native_host = host();
    native_host.ClearDirectoryCache();
    native_host.SetDirectoryCacheMinEntries(10);
    const auto restore = at_scope_end([&] {
        native_host.SetDirectoryCacheMinEntries(10'000);
        native_host.ClearDirectoryCache();
    });

    const auto cached_old = native_host.FetchDirectoryListing(dir_a_sub.native(), 0);
    REQUIRE(cached_old);

    REQUIRE(native_host.Rename(dir_a.native(), dir_b.native()));
    REQUIRE(native_host.Rename(dir_c.native(), dir_a.native()));

    const auto fetched_new = native_host.FetchDirectoryListing(dir_a_sub.native(), 0);
    REQUIRE(fetched_new);
    bool found_new = false;
    bool found_old = false;
    for( unsigned i = 0; i != (*fetched_new)->Count(); ++i ) {
        const std::string_view fn = (*fetched_new)->Filename(i);
        if( fn.starts_with("new_") )
            found_new = true;
        if( fn.starts_with("old_") )
            found_old = true;
    }
    CHECK(found_new);
    CHECK_FALSE(found_old);
}
} // namespace VFSNativeTests

#undef PREFIX
