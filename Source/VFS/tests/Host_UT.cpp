// Copyright (C) 2024-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "TestEnv.h"
#include <VFS/VFS.h>

#define PREFIX "nc::vfs::Host "

namespace HostTest {

using namespace nc;
using namespace nc::vfs;

TEST_CASE(PREFIX "FetchSingleItemListing")
{
    struct FakeHost final : Host {
        FakeHost() : Host("/", nullptr, "fake") {}
        using EST = std::expected<VFSStat, Error>;
        std::function<EST(std::string_view, unsigned long, const VFSCancelChecker &)> on_stat;
        EST Stat(std::string_view _path, unsigned long _flags, const VFSCancelChecker &_cancel_checker) override
        {
            if( on_stat )
                return on_stat(_path, _flags, _cancel_checker);
            FAIL("Unexpected Host::Stat call");
            return std::unexpected(Error{Error::POSIX, ENOTSUP});
        }
    };

    auto host = std::make_shared<FakeHost>();

    VFSListingPtr listing;
    SECTION("Not absolute path")
    {
        REQUIRE(!host->FetchSingleItemListing("not absolute path", VFSFlags::None));
    }
    SECTION("Single reg-file listing")
    {
        host->on_stat = [](std::string_view _path, unsigned long, const VFSCancelChecker &) -> FakeHost::EST {
            REQUIRE(_path == "/my/file.txt");
            VFSStat st;
            st.size = 42;
            st.mode_bits.reg = true;
            return st;
        };
        listing = host->FetchSingleItemListing("/my/file.txt", VFSFlags::None).value();
        REQUIRE(listing);
        REQUIRE(listing->Host() == host);
        REQUIRE(listing->Count() == 1);
        REQUIRE(listing->HasCommonDirectory());
        REQUIRE(listing->Directory() == "/my/");
        const auto item = listing->Item(0);
        REQUIRE(item.Directory() == "/my/");
        REQUIRE(item.Filename() == "file.txt");
        REQUIRE(item.Size() == 42);
        REQUIRE(item.UnixMode() == S_IFREG);
    }
    SECTION("Removes trailing slashes")
    {
        host->on_stat = [](std::string_view _path, unsigned long, const VFSCancelChecker &) -> FakeHost::EST {
            REQUIRE(_path == "/my/file.txt");
            VFSStat st;
            st.size = 42;
            st.mode_bits.reg = true;
            return st;
        };
        listing = host->FetchSingleItemListing("/my/file.txt///", VFSFlags::None).value();
        REQUIRE(listing);
        REQUIRE(listing->Directory() == "/my/");
        const auto item = listing->Item(0);
        REQUIRE(item.Directory() == "/my/");
        REQUIRE(item.Filename() == "file.txt");
    }
}

// TODO: CalculateDirectorySize

TEST_CASE(PREFIX "Unsupported methods")
{
    const auto host = std::make_shared<Host>("/", nullptr, "dummy");
    const Error enotsup = Error{Error::POSIX, ENOTSUP};
    // ...
    REQUIRE(host->FetchDirectoryListing("/some/path", 0).error() == enotsup);
    REQUIRE(host->IterateDirectoryListing("/some/path", [](auto &) { return false; }).error() == enotsup);
    REQUIRE(host->Stat("/some/path", 0).error() == enotsup);
    REQUIRE(host->StatFS("/some/path").error() == enotsup);
    REQUIRE(host->CreateFile("/some/path").error() == enotsup);
    REQUIRE(host->CreateDirectory("/some/path", 42).error() == enotsup);
    REQUIRE(host->ReadSymlink("/some/path").error() == enotsup);
    REQUIRE(host->CreateSymlink("/some/path1", "/some/path2").error() == enotsup);
    REQUIRE(host->Rename("/some/path1", "/some/path2").error() == enotsup);
    REQUIRE(host->Unlink("/some/path").error() == enotsup);
    REQUIRE(host->RemoveDirectory("/some/path").error() == enotsup);
    REQUIRE(host->Trash("/some/path").error() == enotsup);
    REQUIRE(host->SetFlags("/some/path", 0, 0).error() == enotsup);
    REQUIRE(host->SetPermissions("/some/path", 42).error() == enotsup);
    REQUIRE(host->SetOwnership("/some/path", 42, 42).error() == enotsup);
    REQUIRE(host->SetTimes("/some/path", std::nullopt, std::nullopt, std::nullopt, std::nullopt).error() == enotsup);
    REQUIRE(host->FetchUsers().error() == enotsup);
    REQUIRE(host->FetchGroups().error() == enotsup);
    // ...
}

} // namespace HostTest

#undef PREFIX
