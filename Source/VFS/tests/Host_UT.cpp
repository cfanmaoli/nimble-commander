// Copyright (C) 2024-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "TestEnv.h"
#include <VFS/VFS.h>
#include "../source/NetWebDAV/Cache.h"
#include "../source/NetWebDAV/Internal.h"
#include "../source/NetWebDAV/ReadBuffer.h"
#include "../source/NetWebDAV/WriteBuffer.h"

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

TEST_CASE(PREFIX "WebDAV ReadBuffer and WriteBuffer handle empty reads, growth, and compaction")
{
    webdav::ReadBuffer rb;
    CHECK(rb.Empty());
    CHECK(rb.ReadAllAsString().empty());

    std::string expected;
    std::string chunk(4096, 'A');
    for( int i = 0; i < 24; ++i ) {
        std::ranges::fill(chunk, static_cast<char>('A' + (i % 26)));
        CHECK(webdav::ReadBuffer::Write(chunk.data(), 1, chunk.size(), &rb) == chunk.size());
        expected += chunk;
        if( i % 2 == 1 ) {
            std::string out(2048, '\0');
            REQUIRE(rb.Read(out.data(), out.size()) == out.size());
            CHECK(out == expected.substr(0, out.size()));
            expected.erase(0, out.size());
        }
    }
    CHECK(rb.ReadAllAsString() == expected);
    CHECK(rb.Empty());

    webdav::WriteBuffer wb;
    CHECK(wb.Empty());
    std::string wb_expected;
    for( int i = 0; i < 24; ++i ) {
        std::ranges::fill(chunk, static_cast<char>('a' + (i % 26)));
        wb.Write(chunk.data(), chunk.size());
        wb_expected += chunk;
        if( i % 2 == 1 ) {
            std::string out(3000, '\0');
            REQUIRE(wb.Read(out.data(), out.size()) == out.size());
            CHECK(out == wb_expected.substr(0, out.size()));
            wb_expected.erase(0, out.size());
        }
    }
    std::string rest(wb_expected.size(), '\0');
    REQUIRE(wb.Read(rest.data(), rest.size()) == wb_expected.size());
    CHECK(rest == wb_expected);
    CHECK(wb.Empty());
}

TEST_CASE(PREFIX "WebDAV Cache CommitMove and re-entrant observer")
{
    webdav::Cache cache;
    unsigned long ticket = 0;
    bool observer_ran = false;
    bool reentrant_ok = false;
    ticket = cache.Observe("/old/", [&] {
        observer_ran = true;
        cache.StopObserving(ticket);
        reentrant_ok = !cache.Listing("/new/").has_value(); // just verify no deadlock
    });

    webdav::PropFindResponse entry;
    entry.filename = "doc.txt";
    entry.size = 42;
    cache.CommitListing("/old/", {entry});
    REQUIRE(cache.Listing("/old/").has_value());

    cache.CommitMove("/old/", "/new/");
    CHECK_FALSE(cache.Listing("/old/").has_value());
    const auto moved_listing = cache.Listing("/new/");
    REQUIRE(moved_listing.has_value());
    REQUIRE(moved_listing->size() == 1);
    CHECK((*moved_listing)[0].filename == "doc.txt");
    CHECK(observer_ran);
    CHECK(reentrant_ok);
}

} // namespace HostTest

#undef PREFIX
