// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "../source/NetFTP/Cache.h"
#include "../source/NetFTP/Internals.h"
#include <arpa/inet.h>
#include <atomic>
#include <chrono>
#include <cstring>
#include <netinet/in.h>
#include <string>
#include <sys/socket.h>
#include <thread>
#include <unistd.h>

#define PREFIX "nc::vfs::ftp::Internals "

namespace NetFTPTests {

using namespace nc::vfs::ftp;
using namespace std::chrono_literals;

namespace {

// A TCP listener on loopback that accepts a client socket and never sends any bytes, simulating
// a blackholed FTP server after a VPN or network switch.
class SilentTCPServer
{
public:
    SilentTCPServer()
    {
        m_ListenFD = ::socket(AF_INET, SOCK_STREAM, 0);
        REQUIRE(m_ListenFD >= 0);

        sockaddr_in addr{};
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        addr.sin_port = 0;
        REQUIRE(::bind(m_ListenFD, reinterpret_cast<const sockaddr *>(&addr), sizeof(addr)) == 0);
        REQUIRE(::listen(m_ListenFD, 4) == 0);

        socklen_t len = sizeof(addr);
        REQUIRE(::getsockname(m_ListenFD, reinterpret_cast<sockaddr *>(&addr), &len) == 0);
        m_Port = ntohs(addr.sin_port);

        m_AcceptThread = std::thread([this] {
            const int client = ::accept(m_ListenFD, nullptr, nullptr);
            if( client >= 0 )
                m_ClientFD.store(client, std::memory_order_release);
        });
    }

    ~SilentTCPServer()
    {
        if( m_ListenFD >= 0 ) {
            ::shutdown(m_ListenFD, SHUT_RDWR);
            ::close(m_ListenFD);
        }
        if( m_AcceptThread.joinable() )
            m_AcceptThread.join();
        if( const int client = m_ClientFD.exchange(-1, std::memory_order_acq_rel); client >= 0 )
            ::close(client);
    }

    SilentTCPServer(const SilentTCPServer &) = delete;
    SilentTCPServer &operator=(const SilentTCPServer &) = delete;

    [[nodiscard]] uint16_t Port() const noexcept { return m_Port; }

private:
    int m_ListenFD = -1;
    std::atomic_int m_ClientFD{-1};
    uint16_t m_Port = 0;
    std::thread m_AcceptThread;
};

} // namespace

TEST_CASE(PREFIX "PerformMulti honors cancellation promptly on a blackholed FTP socket")
{
    // Regression for #715: PerformMulti previously blocked in curl_multi_wait(10000ms) without
    // checking cancellation, hanging indefinitely on stalled sockets after VPN/network switches.
    const SilentTCPServer server;

    CURLInstance inst;
    inst.curl = curl_easy_init();
    inst.curlm = curl_multi_init();
    REQUIRE(inst.curl != nullptr);
    REQUIRE(inst.curlm != nullptr);

    const std::string url = "ftp://127.0.0.1:" + std::to_string(server.Port()) + "/";
    inst.EasySetOpt(CURLOPT_URL, url.c_str());
    inst.EasySetOpt(CURLOPT_NOSIGNAL, 1L);
    REQUIRE(inst.Attach() == CURLM_OK);

    const auto started = std::chrono::steady_clock::now();
    const CURLcode rc = inst.PerformMulti([started] { return std::chrono::steady_clock::now() - started >= 150ms; });
    const auto elapsed = std::chrono::steady_clock::now() - started;

    CHECK(rc == CURLE_ABORTED_BY_CALLBACK);
    CHECK(elapsed < 3s);
    // Destructor must safely detach the still-attached handle before cleaning up curl/curlm.
}

TEST_CASE(PREFIX "ParseListing parses standard UNIX FTP listings and ignores empty/malformed lines")
{
    const char *raw = "drwxr-xr-x 2 ftp ftp 4096 Jan 15 10:30 docs\r\n"
                      "-rw-r--r-- 1 ftp ftp 12345 Feb 20 2024 report.pdf\r\n"
                      "lrwxrwxrwx 1 ftp ftp 10 Mar 01 12:00 latest -> report.pdf\r\n"
                      "\r\n"
                      "total 16\r\n";

    const auto dir = ParseListing(raw);
    REQUIRE(dir != nullptr);
    REQUIRE(dir->entries.size() == 3);

    CHECK(dir->entries[0].name == "docs");
    CHECK(S_ISDIR(dir->entries[0].mode));

    CHECK(dir->entries[1].name == "report.pdf");
    CHECK(S_ISREG(dir->entries[1].mode));
    CHECK(dir->entries[1].size == 12345);

    CHECK(dir->entries[2].name == "latest");
    CHECK(S_ISLNK(dir->entries[2].mode));
}

TEST_CASE(PREFIX "ReadBuffer and WriteBuffer handle partial reads, discards, and exhaustion")
{
    ReadBuffer rb;
    CHECK(rb.Size() == 0);
    const char data[] = "abcdef";
    CHECK(ReadBuffer::Write(data, 1, 6, &rb) == 6);
    CHECK(rb.Size() == 6);
    rb.Discard(2);
    CHECK(rb.Size() == 4);
    CHECK(std::memcmp(rb.Data(), "cdef", 4) == 0);
    rb.Clear();
    CHECK(rb.Size() == 0);

    WriteBuffer wb;
    CHECK(wb.Exhausted());
    wb.Write("0123456789", 10);
    CHECK(wb.Size() == 10);
    CHECK_FALSE(wb.Exhausted());

    char out[4] = {};
    CHECK(WriteBuffer::Read(out, 1, 4, &wb) == 4);
    CHECK(std::memcmp(out, "0123", 4) == 0);
    CHECK(wb.Consumed() == 4);
    wb.DiscardConsumed();
    CHECK(wb.Consumed() == 0);
    CHECK(wb.Size() == 6);

    char rest[10] = {};
    CHECK(WriteBuffer::Read(rest, 1, 10, &wb) == 6);
    CHECK(std::memcmp(rest, "456789", 6) == 0);
    CHECK(wb.Exhausted());
}

TEST_CASE(PREFIX "Cache handles indexed lookup, directory rename, dirty normalization, and re-entrant callback")
{
    Cache cache;
    std::string last_notified;
    bool callback_verified = false;
    cache.SetChangesCallback([&](const std::string &_at_dir) {
        last_notified = _at_dir;
        // Must not deadlock when re-entering cache queries from the callback.
        callback_verified = (cache.FindDirectory(_at_dir) != nullptr);
    });

    auto root = std::make_shared<Directory>();
    root->entries.emplace_back("file.txt");
    root->entries.back().size = 123;
    root->entries.back().mode = S_IFREG | 0644;
    root->entries.emplace_back("dirA");
    root->entries.back().mode = S_IFDIR | 0755;
    cache.InsertLISTDirectory("/", root);

    auto dir_a = std::make_shared<Directory>();
    dir_a->entries.emplace_back("inner.txt");
    dir_a->entries.back().size = 7;
    dir_a->entries.back().mode = S_IFREG | 0644;
    cache.InsertLISTDirectory("/dirA", dir_a);

    auto found_root = cache.FindDirectory("/");
    REQUIRE(found_root != nullptr);
    REQUIRE(found_root->EntryByName("file.txt") != nullptr);
    CHECK(found_root->EntryByName("file.txt")->size == 123);

    // Same-dir file rename
    cache.CommitRename("/file.txt", "/renamed.txt");
    found_root = cache.FindDirectory("/");
    REQUIRE(found_root != nullptr);
    CHECK(found_root->EntryByName("file.txt") == nullptr);
    REQUIRE(found_root->EntryByName("renamed.txt") != nullptr);
    CHECK(found_root->EntryByName("renamed.txt")->size == 123);

    // Same-dir file rename overwriting an existing entry must leave no duplicate and keep index consistent.
    auto dir_same = std::make_shared<Directory>();
    dir_same->entries.emplace_back("src.txt");
    dir_same->entries.back().size = 456;
    dir_same->entries.back().mode = S_IFREG | 0644;
    dir_same->entries.emplace_back("dst.txt");
    dir_same->entries.back().size = 12;
    dir_same->entries.back().mode = S_IFREG | 0644;
    cache.InsertLISTDirectory("/sameDir", dir_same);
    cache.CommitRename("/sameDir/src.txt", "/sameDir/dst.txt");
    const auto found_same = cache.FindDirectory("/sameDir/");
    REQUIRE(found_same != nullptr);
    CHECK(found_same->entries.size() == 1);
    CHECK(found_same->entries.size() == found_same->name_to_index.size());
    CHECK(found_same->EntryByName("src.txt") == nullptr);
    REQUIRE(found_same->EntryByName("dst.txt") != nullptr);
    CHECK(found_same->EntryByName("dst.txt")->size == 456);

    // Cross-dir file move
    cache.CommitRename("/renamed.txt", "/dirA/moved.txt");
    auto found_a = cache.FindDirectory("/dirA/");
    REQUIRE(found_a != nullptr);
    REQUIRE(found_a->EntryByName("moved.txt") != nullptr);
    CHECK(found_a->EntryByName("moved.txt")->size == 123);

    // Directory rename must re-key "/dirA/" -> "/dirB/" instead of clobbering "/"
    const auto orig_dir_a = cache.FindDirectory("/dirA/");
    REQUIRE(orig_dir_a != nullptr);
    cache.CommitRename("/dirA", "/dirB");
    CHECK(orig_dir_a->path == "/dirA/");
    CHECK(cache.FindDirectory("/dirA/") == nullptr);
    auto found_b = cache.FindDirectory("/dirB/");
    REQUIRE(found_b != nullptr);
    CHECK(found_b->path == "/dirB/");
    CHECK(found_b->EntryByName("inner.txt") != nullptr);
    CHECK(cache.FindDirectory("/") != nullptr);

    // Cross-dir file move overwriting an existing destination entry must not leave duplicates.
    auto dir_c = std::make_shared<Directory>();
    dir_c->entries.emplace_back("dup.txt");
    dir_c->entries.back().size = 1;
    dir_c->entries.back().mode = S_IFREG | 0644;
    cache.InsertLISTDirectory("/dirC", dir_c);
    auto dir_d = std::make_shared<Directory>();
    dir_d->entries.emplace_back("dup.txt");
    dir_d->entries.back().size = 99;
    dir_d->entries.back().mode = S_IFREG | 0644;
    cache.InsertLISTDirectory("/dirD", dir_d);
    cache.CommitRename("/dirD/dup.txt", "/dirC/dup.txt");
    const auto found_c = cache.FindDirectory("/dirC/");
    REQUIRE(found_c != nullptr);
    int dup_count = 0;
    uint64_t dup_size = 0;
    for( const auto &e : found_c->entries ) {
        if( e.name == "dup.txt" ) {
            ++dup_count;
            dup_size = e.size;
        }
    }
    CHECK(dup_count == 1);
    CHECK(dup_size == 99);

    // Directory rename over an existing cached destination directory replaces it cleanly.
    cache.CommitRename("/dirB", "/dirC");
    CHECK(cache.FindDirectory("/dirB/") == nullptr);
    const auto replaced_c = cache.FindDirectory("/dirC/");
    REQUIRE(replaced_c != nullptr);
    CHECK(replaced_c->path == "/dirC/");
    CHECK(replaced_c->EntryByName("inner.txt") != nullptr);

    // MarkDirectoryDirty normalizes missing trailing slash
    cache.MarkDirectoryDirty("/dirC");
    CHECK(cache.FindDirectory("/dirC/")->IsOutdated());

    // Re-entrant callback check
    cache.CommitNewFile("/newfile.txt");
    CHECK(last_notified == "/");
    CHECK(callback_verified);
}

TEST_CASE(PREFIX "Cache CommitRename with missing source marks stale directory dirty and drops overwritten target")
{
    Cache cache;

    SECTION("same-directory rename when source is absent from cached listing")
    {
        auto dir = std::make_shared<Directory>();
        dir->entries.emplace_back("target.txt");
        dir->entries.back().size = 50;
        dir->entries.back().mode = S_IFREG | 0644;
        dir->entries.emplace_back("keep.txt");
        dir->entries.back().size = 10;
        dir->entries.back().mode = S_IFREG | 0644;
        cache.InsertLISTDirectory("/work", dir);

        cache.CommitRename("/work/uncached_src.txt", "/work/target.txt");
        const auto updated = cache.FindDirectory("/work/");
        REQUIRE(updated != nullptr);
        CHECK(updated->dirty_structure);
        CHECK(updated->IsOutdated());
        CHECK(updated->EntryByName("target.txt") == nullptr);
        REQUIRE(updated->EntryByName("keep.txt") != nullptr);
        CHECK(updated->EntryByName("keep.txt")->size == 10);
    }

    SECTION("cross-directory rename when source is absent from cached source directory")
    {
        auto src_dir = std::make_shared<Directory>();
        src_dir->entries.emplace_back("other.txt");
        src_dir->entries.back().size = 5;
        src_dir->entries.back().mode = S_IFREG | 0644;
        cache.InsertLISTDirectory("/src", src_dir);

        auto dst_dir = std::make_shared<Directory>();
        dst_dir->entries.emplace_back("target.txt");
        dst_dir->entries.back().size = 77;
        dst_dir->entries.back().mode = S_IFREG | 0644;
        dst_dir->entries.emplace_back("stay.txt");
        dst_dir->entries.back().size = 33;
        dst_dir->entries.back().mode = S_IFREG | 0644;
        cache.InsertLISTDirectory("/dst", dst_dir);

        cache.CommitRename("/src/missing_src.txt", "/dst/target.txt");
        const auto updated_dst = cache.FindDirectory("/dst/");
        REQUIRE(updated_dst != nullptr);
        CHECK(updated_dst->dirty_structure);
        CHECK(updated_dst->IsOutdated());
        CHECK(updated_dst->EntryByName("target.txt") == nullptr);
        REQUIRE(updated_dst->EntryByName("stay.txt") != nullptr);
        CHECK(updated_dst->EntryByName("stay.txt")->size == 33);
    }

    SECTION("cross-directory rename when source directory is not cached at all")
    {
        auto dst_dir = std::make_shared<Directory>();
        dst_dir->entries.emplace_back("target.txt");
        dst_dir->entries.back().size = 88;
        dst_dir->entries.back().mode = S_IFREG | 0644;
        cache.InsertLISTDirectory("/dst2", dst_dir);

        cache.CommitRename("/uncached_dir/src.txt", "/dst2/target.txt");
        const auto updated_dst = cache.FindDirectory("/dst2/");
        REQUIRE(updated_dst != nullptr);
        CHECK(updated_dst->dirty_structure);
        CHECK(updated_dst->IsOutdated());
        CHECK(updated_dst->EntryByName("target.txt") == nullptr);
    }
}

TEST_CASE(PREFIX "Cache cross-directory CommitRename propagates dirty flag to destination directory")
{
    Cache cache;

    auto src_dir = std::make_shared<Directory>();
    src_dir->entries.emplace_back("dirty.txt");
    src_dir->entries.back().size = 100;
    src_dir->entries.back().mode = S_IFREG | 0644;
    src_dir->entries.emplace_back("clean.txt");
    src_dir->entries.back().size = 200;
    src_dir->entries.back().mode = S_IFREG | 0644;
    cache.InsertLISTDirectory("/src", src_dir);
    cache.MakeEntryDirty("/src/dirty.txt");

    auto dst_dirty = std::make_shared<Directory>();
    cache.InsertLISTDirectory("/dst_dirty", dst_dirty);

    auto dst_clean = std::make_shared<Directory>();
    cache.InsertLISTDirectory("/dst_clean", dst_clean);

    cache.CommitRename("/src/dirty.txt", "/dst_dirty/moved_dirty.txt");
    const auto updated_dirty = cache.FindDirectory("/dst_dirty/");
    REQUIRE(updated_dirty != nullptr);
    CHECK(updated_dirty->has_dirty_items);
    const auto *moved_dirty = updated_dirty->EntryByName("moved_dirty.txt");
    REQUIRE(moved_dirty != nullptr);
    CHECK(moved_dirty->dirty);

    cache.CommitRename("/src/clean.txt", "/dst_clean/moved_clean.txt");
    const auto updated_clean = cache.FindDirectory("/dst_clean/");
    REQUIRE(updated_clean != nullptr);
    CHECK_FALSE(updated_clean->has_dirty_items);
    const auto *moved_clean = updated_clean->EntryByName("moved_clean.txt");
    REQUIRE(moved_clean != nullptr);
    CHECK_FALSE(moved_clean->dirty);
}

} // namespace NetFTPTests

#undef PREFIX
