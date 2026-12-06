// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "TestEnv.h"
#include <VFS/NetSFTP.h>
#include "../source/NetSFTP/OpenSSHSession.h"
#include <Base/dispatch_cpp.h>
#include <Base/DispatchGroup.h>
#include <Base/WriteAtomically.h>
#include <Base/algo.h>
#include <set>
#include <dirent.h>
#include <csignal>
#include <fstream>
#include <iostream>
#include <random>
#include <sys/stat.h>
#include <thread>
#include <libproc.h>

using namespace nc;
using namespace nc::vfs;
using namespace std::string_literals;

#define PREFIX "VFSSFTP "

// Alpine Linux 3.21 running in a Docker container.
// Note: OpenSSH 9.9 (shipped with Alpine 3.21) removed DSA key support entirely,
// so DSA-based authentication tests are not included.
static const auto g_Alpine_Address = "127.0.0.1";
static const auto g_Alpine_Port = 9022;

// User1: password only
static const auto g_Alpine_User1 = "user1";
static const auto g_Alpine_User1Passwd = "Oc6har5tOu34";

// User2: RSA key
static const auto g_Alpine_User2 = "user2";
static const std::string_view g_Alpine_User2RSA =
    "-----BEGIN OPENSSH PRIVATE KEY-----\n"
    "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\n"
    "-----END OPENSSH PRIVATE KEY-----\n";

// User3: ECDSA key
static const auto g_Alpine_User3 = "user3";
static const std::string_view g_Alpine_User3ECDSA =
    "-----BEGIN OPENSSH PRIVATE KEY-----\n"
    "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAaAAAABNlY2RzYS\n"
    "1zaGEyLW5pc3RwMjU2AAAACG5pc3RwMjU2AAAAQQS812n7vVlY9U6qOV/7OSjV52ZErs/l\n"
    "jdECY2Mg18a+LVvIUpjmhjUPMWrcDu/do7ujZRN1TIC3wKOruwgjnuR0AAAAwCLQRKMi0E\n"
    "SjAAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBLzXafu9WVj1Tqo5\n"
    "X/s5KNXnZkSuz+WN0QJjYyDXxr4tW8hSmOaGNQ8xatwO792ju6NlE3VMgLfAo6u7CCOe5H\n"
    "QAAAAhAJLzFa7asp+9KxTuFZuvmB6aBLu5WixfnHe+qM2ZFP4NAAAAIG1pZ3VuQE1pY2hh\n"
    "ZWxzLU1CUC0xMy0yMDIwLmxvY2FsAQIDBAUGBw==\n"
    "-----END OPENSSH PRIVATE KEY-----\n";

// User4: ED25519 key
static const auto g_Alpine_User4 = "user4";
static const std::string_view g_Alpine_User4ED25519 =
    "-----BEGIN OPENSSH PRIVATE KEY-----\n"
    "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW\n"
    "QyNTUxOQAAACDM4bb72J7DYM6UNKM3kV+426AhSgVhzGxJbHQgTOFKfgAAAKgiEChtIhAo\n"
    "bQAAAAtzc2gtZWQyNTUxOQAAACDM4bb72J7DYM6UNKM3kV+426AhSgVhzGxJbHQgTOFKfg\n"
    "AAAEBqF1ElZs7VtcsZoXspzq0kz8NKVcKl1tyYqIDPanj1fMzhtvvYnsNgzpQ0ozeRX7jb\n"
    "oCFKBWHMbElsdCBM4Up+AAAAIG1pZ3VuQE1pY2hhZWxzLU1CUC0xMy0yMDIwLmxvY2FsAQ\n"
    "IDBAU=\n"
    "-----END OPENSSH PRIVATE KEY-----\n";

// User6: password, SFTP-only
static const auto g_Alpine_User6 = "user6";
static const auto g_Alpine_User6Passwd = "QPC89AM!SPk9";

// User7: password-protected RSA key
static const auto g_Alpine_User7 = "user7";
static const auto g_Alpine_User7Passwd = "ptBd980Bi2*W";
static const std::string_view g_Alpine_User7RSA =
    "-----BEGIN OPENSSH PRIVATE KEY-----\n"
    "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\n"
    "-----END OPENSSH PRIVATE KEY-----\n";

// User8: password-protected ECDSA key
static const auto g_Alpine_User8 = "user8";
static const auto g_Alpine_User8Passwd = "xf2pGC*Bc64W";
static const std::string_view g_Alpine_User8ECDSA =
    "-----BEGIN OPENSSH PRIVATE KEY-----\n"
    "b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABDnncxRQM\n"
    "7NrCCDKsLUEKOAAAAAEAAAAAEAAABoAAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlz\n"
    "dHAyNTYAAABBBHCQH8BJn7QKBnPizD+fmM6RNbhpGGpPZ+YaMmCxCx2hI/UN6k9mKEMhia\n"
    "PxUSfpcJjq2Qj/jkTcKzOA5GgraO0AAADA6GeECVKbb7+qqLW02G21pA252YY6s/ZZBenE\n"
    "Rq+Gm32s33s/dF4OLCzl1OwOtUd5buOcWi16jdD5UmsClPgxVXwTjeI2aw6PQvtWEiBYgV\n"
    "OJ4s/760ZnGFKVCVkkiqNGxEEcx+w7aPL2LW4EGyQMX8qIEktLm7ToI2tglaL5vTcgYNLG\n"
    "NqvcNanaolJyINJ/iEPaMuLAm2NgZRIsTMoa2PLBchOuMyO9h04M21znHOSPwbZU25sWjx\n"
    "oY+GJX67xD\n"
    "-----END OPENSSH PRIVATE KEY-----\n";

// User9: password-protected ED25519 key
static const auto g_Alpine_User9 = "user9";
static const auto g_Alpine_User9Passwd = "YJH8G#oV6P2G";
static const std::string_view g_Alpine_User9ED25519 =
    "-----BEGIN OPENSSH PRIVATE KEY-----\n"
    "b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABAiOJoI0B\n"
    "SGmMQy/b6d03qdAAAAEAAAAAEAAAAzAAAAC3NzaC1lZDI1NTE5AAAAIEVyr5jry9GdvxXO\n"
    "5IySySIWmJbyglBLfrxaorba+wfEAAAAsDU1L1aNMprNNTRhmUGo92DxXCfoF0Wkz2tYlR\n"
    "LvPaVFpv1p0elTa9hEbU7inAryj39G16ZVxBetyea7nTcNf/RzqVkrmDxXxMw+JI68jxo7\n"
    "JB6CgiE6EXLBbLV4+ar+GvTXJtWrmHC91Iv/sE2jyaBkZdfI+G43ATN7aYi8M8KOGW57LE\n"
    "h823bwHH3o6wOJJ2js4i95xNpCsOHIRyg7Dy2EP8lJ2Is6c3+IaX4N2xoi\n"
    "-----END OPENSSH PRIVATE KEY-----\n";

// Root user: ED25519 key (same as user4)
static const auto g_Alpine_root = "root";
static const std::string_view g_Alpine_RootED25519 = g_Alpine_User4ED25519;

static std::shared_ptr<SFTPHost> hostForAlpine_User1_Pwd()
{
    return std::make_shared<SFTPHost>(
        g_Alpine_Address, g_Alpine_User1, g_Alpine_User1Passwd, "", g_Alpine_Port, "", SFTPEngine::LibSSH2);
}

static std::shared_ptr<SFTPHost> hostForAlpine_User2_RSA()
{
    const TestDir td;
    const auto path = td.directory / "key";
    REQUIRE(nc::base::WriteAtomically(
        path, {reinterpret_cast<const std::byte *>(g_Alpine_User2RSA.data()), g_Alpine_User2RSA.length()}));
    return std::make_shared<SFTPHost>(
        g_Alpine_Address, g_Alpine_User2, "", path, g_Alpine_Port, "", SFTPEngine::LibSSH2);
}

static std::shared_ptr<SFTPHost> hostForAlpine_User3_ECDSA()
{
    const TestDir td;
    const auto path = td.directory / "key";
    REQUIRE(nc::base::WriteAtomically(
        path, {reinterpret_cast<const std::byte *>(g_Alpine_User3ECDSA.data()), g_Alpine_User3ECDSA.length()}));
    return std::make_shared<SFTPHost>(
        g_Alpine_Address, g_Alpine_User3, "", path, g_Alpine_Port, "", SFTPEngine::LibSSH2);
}

static std::shared_ptr<SFTPHost> hostForAlpine_User4_ED25519()
{
    const TestDir td;
    const auto path = td.directory / "key";
    REQUIRE(nc::base::WriteAtomically(
        path, {reinterpret_cast<const std::byte *>(g_Alpine_User4ED25519.data()), g_Alpine_User4ED25519.length()}));
    return std::make_shared<SFTPHost>(
        g_Alpine_Address, g_Alpine_User4, "", path, g_Alpine_Port, "", SFTPEngine::LibSSH2);
}

static std::shared_ptr<SFTPHost> hostForAlpine_User6_Passwd()
{
    return std::make_shared<SFTPHost>(
        g_Alpine_Address, g_Alpine_User6, g_Alpine_User6Passwd, "", g_Alpine_Port, "", SFTPEngine::LibSSH2);
}

static std::shared_ptr<SFTPHost> hostForAlpine_User7_RSA_Passwd()
{
    const TestDir td;
    const auto path = td.directory / "key";
    REQUIRE(nc::base::WriteAtomically(
        path, {reinterpret_cast<const std::byte *>(g_Alpine_User7RSA.data()), g_Alpine_User7RSA.length()}));
    return std::make_shared<SFTPHost>(
        g_Alpine_Address, g_Alpine_User7, g_Alpine_User7Passwd, path, g_Alpine_Port, "", SFTPEngine::LibSSH2);
}

static std::shared_ptr<SFTPHost> hostForAlpine_User8_ECDSA_Passwd()
{
    const TestDir td;
    const auto path = td.directory / "key";
    REQUIRE(nc::base::WriteAtomically(
        path, {reinterpret_cast<const std::byte *>(g_Alpine_User8ECDSA.data()), g_Alpine_User8ECDSA.length()}));
    return std::make_shared<SFTPHost>(
        g_Alpine_Address, g_Alpine_User8, g_Alpine_User8Passwd, path, g_Alpine_Port, "", SFTPEngine::LibSSH2);
}

static std::shared_ptr<SFTPHost> hostForAlpine_User9_ED25519_Passwd()
{
    const TestDir td;
    const auto path = td.directory / "key";
    REQUIRE(nc::base::WriteAtomically(
        path, {reinterpret_cast<const std::byte *>(g_Alpine_User9ED25519.data()), g_Alpine_User9ED25519.length()}));
    return std::make_shared<SFTPHost>(
        g_Alpine_Address, g_Alpine_User9, g_Alpine_User9Passwd, path, g_Alpine_Port, "", SFTPEngine::LibSSH2);
}

static std::shared_ptr<SFTPHost> hostForAlpine_Root_ED25519()
{
    const TestDir td;
    const auto path = td.directory / "key";
    REQUIRE(nc::base::WriteAtomically(
        path, {reinterpret_cast<const std::byte *>(g_Alpine_RootED25519.data()), g_Alpine_RootED25519.length()}));
    return std::make_shared<SFTPHost>(
        g_Alpine_Address, g_Alpine_root, "", path, g_Alpine_Port, "", SFTPEngine::LibSSH2);
}

static void TestAlpineLayoutWithHost(SFTPHost &_host)
{
    // Check the Junction Path of this host
    CHECK(_host.JunctionPath() == _host.ServerUrl());
    if( _host.User().empty() )
        CHECK(_host.MakePathVerbose("/Blah/") == "sftp://"s + _host.ServerUrl() + "/Blah/");
    else
        CHECK(_host.MakePathVerbose("/Blah/") == "sftp://"s + _host.User() + "@" + _host.ServerUrl() + "/Blah/");

    // Get the listing of a root directory
    VFSListingPtr root_listing = _host.FetchDirectoryListing("/", 0).value();
    REQUIRE(root_listing);
    const auto at = [&](VFSListingPtr _listing, std::string_view _fn) {
        const auto it = std::find_if(
            _listing->begin(), _listing->end(), [_fn](const auto &_entry) { return _entry.Filename() == _fn; });
        if( it != _listing->end() )
            return *it;
        throw std::out_of_range("Not found");
    };

    // Check that all items at the root level are present.
    // Alpine's minimal Docker image does not have a /boot directory and does not use the
    // usr-merge layout, so bin/lib/sbin are real directories rather than symlinks.
    // clang-format off
    const std::set<std::string> expected_root_listing{".dockerenv", "bin", "dev", "etc", "home", "lib",
        "media", "mnt", "opt", "proc", "root", "run", "sbin", "srv", "sys", "tmp", "usr", "var"};
    // clang-format on
    std::set<std::string> fact_root_listing;
    std::transform(root_listing->begin(),
                   root_listing->end(),
                   std::inserter(fact_root_listing, fact_root_listing.begin()),
                   [](auto &e) { return std::string{e.Filename()}; });
    REQUIRE(fact_root_listing == expected_root_listing);

    // Check entry types and permissions at the root level
    CHECK(at(root_listing, ".dockerenv").UnixMode() == (S_IFREG | S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH));
    CHECK(at(root_listing, "bin").UnixMode() == (S_IFDIR | S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH));
    CHECK(at(root_listing, "dev").UnixMode() == (S_IFDIR | S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH));
    CHECK(at(root_listing, "etc").UnixMode() == (S_IFDIR | S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH));
    CHECK(at(root_listing, "home").UnixMode() == (S_IFDIR | S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH));
    CHECK(at(root_listing, "lib").UnixMode() == (S_IFDIR | S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH));
    CHECK(at(root_listing, "media").UnixMode() == (S_IFDIR | S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH));
    CHECK(at(root_listing, "mnt").UnixMode() == (S_IFDIR | S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH));
    CHECK(at(root_listing, "opt").UnixMode() == (S_IFDIR | S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH));
    CHECK(at(root_listing, "proc").UnixMode() == (S_IFDIR | S_IRUSR | S_IXUSR | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH));
    CHECK(at(root_listing, "root").UnixMode() == (S_IFDIR | S_IRWXU));
    CHECK(at(root_listing, "run").UnixMode() == (S_IFDIR | S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH));
    CHECK(at(root_listing, "sbin").UnixMode() == (S_IFDIR | S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH));
    CHECK(at(root_listing, "srv").UnixMode() == (S_IFDIR | S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH));
    CHECK(at(root_listing, "sys").UnixMode() == (S_IFDIR | S_IRUSR | S_IXUSR | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH));
    CHECK(at(root_listing, "tmp").UnixMode() == (S_IFDIR | S_ISVTX | S_IRWXU | S_IRWXG | S_IRWXO));
    CHECK(at(root_listing, "usr").UnixMode() == (S_IFDIR | S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH));
    CHECK(at(root_listing, "var").UnixMode() == (S_IFDIR | S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH));

    // Check raw dirent types — bin/lib/sbin are plain directories on Alpine (no usr-merge)
    CHECK(at(root_listing, ".dockerenv").UnixType() == DT_REG);
    CHECK(at(root_listing, "bin").UnixType() == DT_DIR);
    CHECK(at(root_listing, "dev").UnixType() == DT_DIR);
    CHECK(at(root_listing, "etc").UnixType() == DT_DIR);
    CHECK(at(root_listing, "home").UnixType() == DT_DIR);
    CHECK(at(root_listing, "lib").UnixType() == DT_DIR);
    CHECK(at(root_listing, "media").UnixType() == DT_DIR);
    CHECK(at(root_listing, "mnt").UnixType() == DT_DIR);
    CHECK(at(root_listing, "opt").UnixType() == DT_DIR);
    CHECK(at(root_listing, "proc").UnixType() == DT_DIR);
    CHECK(at(root_listing, "root").UnixType() == DT_DIR);
    CHECK(at(root_listing, "run").UnixType() == DT_DIR);
    CHECK(at(root_listing, "sbin").UnixType() == DT_DIR);
    CHECK(at(root_listing, "srv").UnixType() == DT_DIR);
    CHECK(at(root_listing, "sys").UnixType() == DT_DIR);
    CHECK(at(root_listing, "tmp").UnixType() == DT_DIR);
    CHECK(at(root_listing, "usr").UnixType() == DT_DIR);
    CHECK(at(root_listing, "var").UnixType() == DT_DIR);
}

TEST_CASE(PREFIX "auth via plain password", "[docker]")
{
    const auto host = hostForAlpine_User1_Pwd();
    TestAlpineLayoutWithHost(*host);
    CHECK(host->HomeDir() == "/home/user1");
}

TEST_CASE(PREFIX "auth via RSA key", "[docker]")
{
    const auto host = hostForAlpine_User2_RSA();
    TestAlpineLayoutWithHost(*host);
    CHECK(host->HomeDir() == "/home/user2");
}

TEST_CASE(PREFIX "auth via ECDSA key", "[docker]")
{
    const auto host = hostForAlpine_User3_ECDSA();
    TestAlpineLayoutWithHost(*host);
    CHECK(host->HomeDir() == "/home/user3");
}

TEST_CASE(PREFIX "auth via ED25519 key", "[docker]")
{
    const auto host = hostForAlpine_User4_ED25519();
    TestAlpineLayoutWithHost(*host);
    CHECK(host->HomeDir() == "/home/user4");
}

TEST_CASE(PREFIX "auth via password for SSH-less SFTP", "[docker]")
{
    const auto host = hostForAlpine_User6_Passwd();
    TestAlpineLayoutWithHost(*host);
    CHECK(host->HomeDir() == "/home/user6");
}

TEST_CASE(PREFIX "auth via password-protected RSA key", "[docker]")
{
    const auto host = hostForAlpine_User7_RSA_Passwd();
    TestAlpineLayoutWithHost(*host);
    CHECK(host->HomeDir() == "/home/user7");
}

TEST_CASE(PREFIX "auth via password-protected ECDSA key", "[docker]")
{
    const auto host = hostForAlpine_User8_ECDSA_Passwd();
    TestAlpineLayoutWithHost(*host);
    CHECK(host->HomeDir() == "/home/user8");
}

TEST_CASE(PREFIX "auth via password-protected ED25519 key", "[docker]")
{
    const auto host = hostForAlpine_User9_ED25519_Passwd();
    TestAlpineLayoutWithHost(*host);
    CHECK(host->HomeDir() == "/home/user9");
}

TEST_CASE(PREFIX "doesn't crash on many connections", "[docker]")
{
    auto host = hostForAlpine_User1_Pwd();

    // in this test VFS must simply not crash under this workload.
    // returning errors on this case is ok at the moment
    const nc::base::DispatchGroup grp;
    for( int i = 0; i < 100; ++i )
        grp.Run([&] { std::ignore = host->Stat("/bin/sh", 0); });
    grp.Wait();
}

TEST_CASE(PREFIX "basic read", "[docker]")
{
    const VFSHostPtr host = hostForAlpine_User1_Pwd();
    // /etc/nc_sftp_test is a fixed-content file baked into the Docker image
    const VFSFilePtr file = host->CreateFile("/etc/nc_sftp_test").value();
    REQUIRE(file->Open(VFSFlags::OF_Read));

    const auto contents = file->ReadFile();
    REQUIRE(contents);

    const std::string_view expected{"alpine_sftp_test"};
    REQUIRE(contents->size() == expected.length());
    REQUIRE(memcmp(contents->data(), expected.data(), expected.length()) == 0);
}

TEST_CASE(PREFIX "read link", "[docker]")
{
    const VFSHostPtr host = hostForAlpine_User1_Pwd();
    // On Alpine, /etc/os-release is a symlink to ../usr/lib/os-release
    const std::expected<std::string, nc::Error> link = host->ReadSymlink("/etc/os-release");
    REQUIRE(link);
    REQUIRE(*link == std::string_view("../usr/lib/os-release"));
}

TEST_CASE(PREFIX "create link", "[docker]")
{
    const VFSHostPtr host = hostForAlpine_User1_Pwd();
    const auto lnk_path = "/home/user1/smtest";
    const auto lnk_value = "/path/to/some/rubbish";
    const auto createlink_rc = host->CreateSymlink(lnk_path, lnk_value);
    REQUIRE(createlink_rc);

    const std::expected<std::string, nc::Error> link = host->ReadSymlink(lnk_path);
    REQUIRE(link);
    CHECK(*link == std::string_view(lnk_value));
    CHECK(host->Unlink(lnk_path));
}

TEST_CASE(PREFIX "chmod", "[docker]")
{
    const VFSHostPtr host = hostForAlpine_User1_Pwd();
    const auto path = "/home/user1/chmodtest";

    REQUIRE(easy::VFSEasyCreateEmptyFile(path, host));

    VFSStat st = host->Stat(path, 0).value();
    REQUIRE(st.mode_bits.xusr == 0);

    st.mode_bits.xusr = 1;
    REQUIRE(host->SetPermissions(path, st.mode));

    st = host->Stat(path, 0).value();
    REQUIRE(st.mode_bits.xusr == 1);

    REQUIRE(host->Unlink(path));
}

TEST_CASE(PREFIX "chown", "[docker]")
{
    const VFSHostPtr host = hostForAlpine_Root_ED25519();
    const auto path = "/root/chowntest";

    REQUIRE(easy::VFSEasyCreateEmptyFile(path, host));
    VFSStat st = host->Stat(path, 0).value();

    const auto new_uid = st.uid + 1;
    const auto new_gid = st.gid + 1;
    REQUIRE(host->SetOwnership(path, new_uid, new_gid));

    st = host->Stat(path, 0).value();
    REQUIRE(st.uid == new_uid);
    REQUIRE(st.gid == new_gid);

    REQUIRE(host->Unlink(path));
}

TEST_CASE(PREFIX "FetchUsers", "[docker]")
{
    const VFSHostPtr host = hostForAlpine_User1_Pwd();
    const std::expected<std::vector<VFSUser>, nc::Error> users = host->FetchUsers();
    REQUIRE(users);
    const std::vector<VFSUser> expected_users{
        {.uid = 0, .name = "root", .gecos = "root"},        {.uid = 1, .name = "bin", .gecos = "bin"},
        {.uid = 2, .name = "daemon", .gecos = "daemon"},    {.uid = 4, .name = "lp", .gecos = "lp"},
        {.uid = 5, .name = "sync", .gecos = "sync"},        {.uid = 6, .name = "shutdown", .gecos = "shutdown"},
        {.uid = 7, .name = "halt", .gecos = "halt"},        {.uid = 8, .name = "mail", .gecos = "mail"},
        {.uid = 9, .name = "news", .gecos = "news"},        {.uid = 10, .name = "uucp", .gecos = "uucp"},
        {.uid = 16, .name = "cron", .gecos = "cron"},       {.uid = 21, .name = "ftp", .gecos = ""},
        {.uid = 22, .name = "sshd", .gecos = "sshd"},       {.uid = 35, .name = "games", .gecos = "games"},
        {.uid = 123, .name = "ntp", .gecos = "NTP"},        {.uid = 405, .name = "guest", .gecos = "guest"},
        {.uid = 1000, .name = "user1", .gecos = ""},        {.uid = 1001, .name = "user2", .gecos = ""},
        {.uid = 1002, .name = "user3", .gecos = ""},        {.uid = 1003, .name = "user4", .gecos = ""},
        {.uid = 1004, .name = "user6", .gecos = ""},        {.uid = 1005, .name = "user7", .gecos = ""},
        {.uid = 1006, .name = "user8", .gecos = ""},        {.uid = 1007, .name = "user9", .gecos = ""},
        {.uid = 65534, .name = "nobody", .gecos = "nobody"}};
    CHECK(users == expected_users);
}

TEST_CASE(PREFIX "FetchGroups", "[docker]")
{
    const VFSHostPtr host = hostForAlpine_User1_Pwd();
    const std::expected<std::vector<VFSGroup>, nc::Error> groups = host->FetchGroups();
    REQUIRE(groups);
    const std::vector<VFSGroup> expected_groups{
        {.gid = 0, .name = "root", .gecos = ""},      {.gid = 1, .name = "bin", .gecos = ""},
        {.gid = 2, .name = "daemon", .gecos = ""},    {.gid = 3, .name = "sys", .gecos = ""},
        {.gid = 4, .name = "adm", .gecos = ""},       {.gid = 5, .name = "tty", .gecos = ""},
        {.gid = 6, .name = "disk", .gecos = ""},      {.gid = 7, .name = "lp", .gecos = ""},
        {.gid = 9, .name = "kmem", .gecos = ""},      {.gid = 10, .name = "wheel", .gecos = ""},
        {.gid = 11, .name = "floppy", .gecos = ""},   {.gid = 12, .name = "mail", .gecos = ""},
        {.gid = 13, .name = "news", .gecos = ""},     {.gid = 14, .name = "uucp", .gecos = ""},
        {.gid = 16, .name = "cron", .gecos = ""},     {.gid = 18, .name = "audio", .gecos = ""},
        {.gid = 19, .name = "cdrom", .gecos = ""},    {.gid = 20, .name = "dialout", .gecos = ""},
        {.gid = 21, .name = "ftp", .gecos = ""},      {.gid = 22, .name = "sshd", .gecos = ""},
        {.gid = 23, .name = "input", .gecos = ""},    {.gid = 26, .name = "tape", .gecos = ""},
        {.gid = 27, .name = "video", .gecos = ""},    {.gid = 28, .name = "netdev", .gecos = ""},
        {.gid = 34, .name = "kvm", .gecos = ""},      {.gid = 35, .name = "games", .gecos = ""},
        {.gid = 42, .name = "shadow", .gecos = ""},   {.gid = 82, .name = "www-data", .gecos = ""},
        {.gid = 100, .name = "users", .gecos = ""},   {.gid = 123, .name = "ntp", .gecos = ""},
        {.gid = 300, .name = "abuild", .gecos = ""},  {.gid = 406, .name = "utmp", .gecos = ""},
        {.gid = 999, .name = "ping", .gecos = ""},    {.gid = 1000, .name = "user1", .gecos = ""},
        {.gid = 1001, .name = "user2", .gecos = ""},  {.gid = 1002, .name = "user3", .gecos = ""},
        {.gid = 1003, .name = "user4", .gecos = ""},  {.gid = 1004, .name = "user6", .gecos = ""},
        {.gid = 1005, .name = "user7", .gecos = ""},  {.gid = 1006, .name = "user8", .gecos = ""},
        {.gid = 1007, .name = "user9", .gecos = ""},  {.gid = 65533, .name = "nogroup", .gecos = ""},
        {.gid = 65534, .name = "nobody", .gecos = ""}};
    CHECK(groups == expected_groups);
}

// I had a weird behavior of ssh, which return a permission error when reading past end-of-file.
// That behaviour occured in VFSSeqToRandomWrapper
TEST_CASE(PREFIX "RandomWrappers", "[docker]")
{
    const auto host = hostForAlpine_User2_RSA();

    const VFSFilePtr seq_file = host->CreateFile(host->HomeDir() + "/.ssh/authorized_keys").value();

    const auto wrapper = std::make_shared<VFSSeqToRandomROWrapperFile>(seq_file);
    REQUIRE(wrapper->Open(VFSFlags::OF_Read | VFSFlags::OF_ShLock, nullptr, nullptr));
}

TEST_CASE(PREFIX "Invalid auth", "[docker]")
{
    const TestDir td;
    const auto rsa = td.directory / "rsa";
    REQUIRE(nc::base::WriteAtomically(
        rsa, {reinterpret_cast<const std::byte *>(g_Alpine_User2RSA.data()), g_Alpine_User2RSA.length()}));
    const auto passwdrsa = td.directory / "passwdrsa";
    REQUIRE(nc::base::WriteAtomically(
        passwdrsa, {reinterpret_cast<const std::byte *>(g_Alpine_User7RSA.data()), g_Alpine_User7RSA.length()}));

    // invalid user
    CHECK_THROWS_AS(std::make_shared<SFTPHost>(
                        g_Alpine_Address, "Somebody", "Hello, World!", "", g_Alpine_Port, "", SFTPEngine::LibSSH2),
                    ErrorException);

    // invalid password
    CHECK_THROWS_AS(std::make_shared<SFTPHost>(
                        g_Alpine_Address, g_Alpine_User1, "Hello, World!", "", g_Alpine_Port, "", SFTPEngine::LibSSH2),
                    ErrorException);

    // wrong key type for user (RSA key presented to an ECDSA-keyed user)
    CHECK_THROWS_AS(
        std::make_shared<SFTPHost>(g_Alpine_Address, g_Alpine_User3, "", rsa, g_Alpine_Port, "", SFTPEngine::LibSSH2),
        ErrorException);

    // invalid password for a key
    CHECK_THROWS_AS(std::make_shared<SFTPHost>(
                        g_Alpine_Address, g_Alpine_User7, "Blah", passwdrsa, g_Alpine_Port, "", SFTPEngine::LibSSH2),
                    ErrorException);
}

//==================================================================================================
// The OpenSSH engine. Every test runs the system ssh with a temporary configuration (-F), a temporary
// known_hosts file and no agent, so neither the user's ~/.ssh nor their agent are involved.

namespace {

struct OpenSSHEnv {
    TestDir dir;
    std::filesystem::path config;
    std::filesystem::path known_hosts;

    OpenSSHEnv()
    {
        config = dir.directory / "ssh_config";
        known_hosts = dir.directory / "known_hosts";
        WriteKey("user2_rsa", g_Alpine_User2RSA);
        WriteKey("user3_ecdsa", g_Alpine_User3ECDSA);
        WriteKey("user4_ed25519", g_Alpine_User4ED25519);
        WriteKey("user9_ed25519", g_Alpine_User9ED25519);
        {
            const std::ofstream empty{known_hosts};
        }
        std::ofstream cfg{config};
        cfg << "Host nc-alias\n"
            << "    HostName " << g_Alpine_Address << "\n"
            << "    Port " << g_Alpine_Port << "\n"
            << "    User " << g_Alpine_User4 << "\n"
            << "    IdentityFile " << Key("user4_ed25519") << "\n"
            << "Host nc-alias-root\n"
            << "    HostName " << g_Alpine_Address << "\n"
            << "    Port " << g_Alpine_Port << "\n"
            << "    User root\n"
            << "    IdentityFile " << Key("user4_ed25519") << "\n"
            << "Host *\n"
            << "    StrictHostKeyChecking accept-new\n"
            << "    IdentitiesOnly yes\n"
            << "    IdentityAgent none\n"
            << "    GlobalKnownHostsFile /dev/null\n"
            << "    UserKnownHostsFile " << known_hosts.native() << "\n"
            << "    LogLevel ERROR\n";
    }

    [[nodiscard]] std::string Key(const char *_name) const { return (dir.directory / _name).native(); }

    void WriteKey(const char *_name, std::string_view _key) const
    {
        const auto path = dir.directory / _name;
        REQUIRE(nc::base::WriteAtomically(path, {reinterpret_cast<const std::byte *>(_key.data()), _key.length()}));
        REQUIRE(chmod(path.c_str(), 0600) == 0);
    }

    [[nodiscard]] std::vector<std::string> Arguments() const { return {"-F", config.native()}; }

    [[nodiscard]] SFTPHostOptions Options(std::string _server) const
    {
        SFTPHostOptions options;
        options.server = std::move(_server);
        options.engine = SFTPEngine::OpenSSH;
        options.ssh_arguments = Arguments();
        return options;
    }

    // user4 through the alias
    [[nodiscard]] std::shared_ptr<SFTPHost> Host() const { return std::make_shared<SFTPHost>(Options("nc-alias")); }

    [[nodiscard]] sftp::OpenSSHSession::Params SessionParams() const
    {
        sftp::OpenSSHSession::Params params;
        params.destination = "nc-alias";
        params.extra_arguments = Arguments();
        return params;
    }
};

std::vector<std::byte> RandomBytes(size_t _size, unsigned _seed)
{
    std::mt19937 gen(_seed);
    std::vector<std::byte> bytes(_size);
    for( auto &b : bytes )
        b = static_cast<std::byte>(gen() & 0xFF);
    return bytes;
}

bool WaitUntilProcessIsGone(pid_t _pid)
{
    for( int i = 0; i < 500; ++i ) {
        if( kill(_pid, 0) != 0 && errno == ESRCH )
            return true;
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    return false;
}

} // namespace

TEST_CASE(PREFIX "OpenSSH: a Host alias from the ssh config resolves", "[docker][openssh]")
{
    const OpenSSHEnv env;
    const auto host = env.Host();
    CHECK(host->Engine() == SFTPEngine::OpenSSH);
    CHECK(host->HomeDir() == "/home/user4");
    CHECK(host->JunctionPath() == std::string_view("nc-alias"));
    TestAlpineLayoutWithHost(*host);
}

TEST_CASE(PREFIX "OpenSSH: explicit user, port and key override the config", "[docker][openssh]")
{
    const OpenSSHEnv env;
    SFTPHostOptions options = env.Options(g_Alpine_Address);
    options.user = g_Alpine_User2;
    options.port = g_Alpine_Port;
    options.keypath = env.Key("user2_rsa");
    const auto host = std::make_shared<SFTPHost>(options);
    CHECK(host->HomeDir() == "/home/user2");
    TestAlpineLayoutWithHost(*host);
}

TEST_CASE(PREFIX "OpenSSH: stat and lstat", "[docker][openssh]")
{
    const OpenSSHEnv env;
    const auto host = env.Host();

    const std::expected<VFSStat, Error> st = host->Stat("/etc/nc_sftp_test", 0);
    REQUIRE(st);
    CHECK(st->size == 16);
    CHECK(S_ISREG(st->mode));
    CHECK(st->meaning.mtime);

    const std::expected<VFSStat, Error> lst = host->Stat("/etc/os-release", VFSFlags::F_NoFollow);
    REQUIRE(lst);
    CHECK(S_ISLNK(lst->mode));

    const std::expected<VFSStat, Error> fst = host->Stat("/etc/os-release", 0);
    REQUIRE(fst);
    CHECK(S_ISREG(fst->mode));
}

TEST_CASE(PREFIX "OpenSSH: write and read back a file larger than the pipelining window", "[docker][openssh]")
{
    const OpenSSHEnv env;
    const auto host = env.Host();
    const std::string path = "/home/user4/big.bin";
    constexpr size_t size = (sftp::OpenSSHSession::MaxBytesInFlight * 2) + 12'345;
    const std::vector<std::byte> data = RandomBytes(size, 42);

    SECTION("in one call")
    {
        const VFSFilePtr file = host->CreateFile(path).value();
        REQUIRE(file->Open(VFSFlags::OF_Write | VFSFlags::OF_Create | VFSFlags::OF_Truncate | S_IRUSR | S_IWUSR));
        REQUIRE(file->Write(data.data(), data.size()) == data.size());
        REQUIRE(file->Close());
    }
    SECTION("in odd pieces")
    {
        const VFSFilePtr file = host->CreateFile(path).value();
        REQUIRE(file->Open(VFSFlags::OF_Write | VFSFlags::OF_Create | VFSFlags::OF_Truncate | S_IRUSR | S_IWUSR));
        for( size_t off = 0; off < size; ) {
            const size_t chunk = std::min<size_t>(1'000'003, size - off);
            REQUIRE(file->Write(data.data() + off, chunk) == chunk);
            off += chunk;
        }
        REQUIRE(file->Close());
    }

    CHECK(host->Stat(path, 0).value().size == size);

    {
        const VFSFilePtr file = host->CreateFile(path).value();
        REQUIRE(file->Open(VFSFlags::OF_Read));
        CHECK(file->Size() == size);
        std::vector<std::byte> back(size);
        size_t total = 0;
        while( total < size ) {
            const std::expected<size_t, Error> rc = file->Read(back.data() + total, size - total);
            REQUIRE(rc);
            if( *rc == 0 )
                break;
            total += *rc;
        }
        CHECK(total == size);
        CHECK(back == data);
        CHECK(file->Read(back.data(), 100) == 0); // EOF
    }
    {
        // random access in odd steps
        const VFSFilePtr file = host->CreateFile(path).value();
        REQUIRE(file->Open(VFSFlags::OF_Read));
        const uint64_t offset = 5'000'017;
        REQUIRE(file->Seek(offset, VFSFile::Seek_Set) == offset);
        std::vector<std::byte> back(77'777);
        REQUIRE(file->Read(back.data(), back.size()) == back.size());
        CHECK(std::equal(back.begin(), back.end(), data.begin() + offset));
    }

    REQUIRE(host->Unlink(path));
}

TEST_CASE(PREFIX "OpenSSH: rename, also over an existing file", "[docker][openssh]")
{
    const OpenSSHEnv env;
    const auto host = env.Host();
    const auto write = [&](const std::string &_path, std::string_view _content) {
        const VFSFilePtr file = host->CreateFile(_path).value();
        REQUIRE(file->Open(VFSFlags::OF_Write | VFSFlags::OF_Create | VFSFlags::OF_Truncate | S_IRUSR | S_IWUSR));
        REQUIRE(file->Write(_content.data(), _content.size()) == _content.size());
        REQUIRE(file->Close());
    };
    write("/home/user4/a.txt", "AAA");
    write("/home/user4/c.txt", "CCCCC");

    REQUIRE(host->Rename("/home/user4/a.txt", "/home/user4/b.txt"));
    CHECK(!host->Exists("/home/user4/a.txt"));
    CHECK(host->Stat("/home/user4/b.txt", 0).value().size == 3);

    REQUIRE(host->Rename("/home/user4/b.txt", "/home/user4/c.txt"));
    CHECK(!host->Exists("/home/user4/b.txt"));
    CHECK(host->Stat("/home/user4/c.txt", 0).value().size == 3);

    REQUIRE(host->Unlink("/home/user4/c.txt"));
}

TEST_CASE(PREFIX "OpenSSH: rename over an existing file without posix-rename", "[docker][openssh]")
{
    const OpenSSHEnv env;
    const auto write = [](SFTPHost &_host, const std::string &_path, std::string_view _content) {
        const VFSFilePtr file = _host.CreateFile(_path).value();
        REQUIRE(file->Open(VFSFlags::OF_Write | VFSFlags::OF_Create | VFSFlags::OF_Truncate | S_IRUSR | S_IWUSR));
        REQUIRE(file->Write(_content.data(), _content.size()) == _content.size());
        REQUIRE(file->Close());
    };

    // the session level: the server offers posix-rename, which replaces the target atomically
    {
        auto session = sftp::OpenSSHSession::Connect(env.SessionParams());
        REQUIRE(session);
        CHECK((*session)->ServerVersion().HasExtension("posix-rename@openssh.com"));
        const auto host = env.Host();
        write(*host, "/home/user4/pr-a.txt", "AAA");
        write(*host, "/home/user4/pr-b.txt", "BBBBB");
        CHECK(!(*session)->Rename("/home/user4/pr-a.txt", "/home/user4/pr-b.txt")); // plain SFTP refuses
        REQUIRE((*session)->RenameReplacing("/home/user4/pr-a.txt", "/home/user4/pr-b.txt"));
        CHECK(host->Stat("/home/user4/pr-b.txt", 0).value().size == 3);
        CHECK(!host->Exists("/home/user4/pr-a.txt"));
        REQUIRE(host->Unlink("/home/user4/pr-b.txt"));
    }

    // a server without it: the host falls back to "rm + mv"
    SFTPHostOptions options = env.Options("nc-alias");
    options.ignored_extensions = {"posix-rename@openssh.com"};
    const auto host = std::make_shared<SFTPHost>(options);
    {
        auto conn = host->GetConnection();
        REQUIRE(conn);
        CHECK((*conn)->RenameReplacing("/home/user4/x", "/home/user4/y").error() ==
              Error{sftp::ErrorDomain, sftp::Errors::fx_op_unsupported});
        host->ReturnConnection(std::move(*conn));
    }
    write(*host, "/home/user4/fb-a.txt", "AAA");
    write(*host, "/home/user4/fb-c.txt", "CCCCC");
    REQUIRE(host->Rename("/home/user4/fb-a.txt", "/home/user4/fb-c.txt"));
    CHECK(!host->Exists("/home/user4/fb-a.txt"));
    CHECK(host->Stat("/home/user4/fb-c.txt", 0).value().size == 3);
    REQUIRE(host->Unlink("/home/user4/fb-c.txt"));
}

TEST_CASE(PREFIX "OpenSSH: directories", "[docker][openssh]")
{
    const OpenSSHEnv env;
    const auto host = env.Host();
    REQUIRE(host->CreateDirectory("/home/user4/dir", 0755));
    CHECK(host->IsDirectory("/home/user4/dir", 0));
    CHECK((host->Stat("/home/user4/dir", 0).value().mode & 0777) == 0755);
    REQUIRE(host->CreateDirectory("/home/user4/dir/sub", 0700));

    const std::expected<void, Error> not_empty = host->RemoveDirectory("/home/user4/dir");
    REQUIRE(!not_empty);
    CHECK(not_empty.error().Domain() == sftp::ErrorDomain);

    const auto listing = host->FetchDirectoryListing("/home/user4/dir", VFSFlags::F_NoDotDot).value();
    REQUIRE(listing->Count() == 1);
    CHECK(listing->Filename(0) == "sub");
    CHECK(listing->IsDir(0));

    REQUIRE(host->RemoveDirectory("/home/user4/dir/sub"));
    REQUIRE(host->RemoveDirectory("/home/user4/dir"));
    CHECK(!host->Exists("/home/user4/dir"));
}

TEST_CASE(PREFIX "OpenSSH: symlinks", "[docker][openssh]")
{
    const OpenSSHEnv env;
    const auto host = env.Host();
    REQUIRE(host->CreateSymlink("/home/user4/lnk", "/etc/nc_sftp_test"));
    CHECK(host->ReadSymlink("/home/user4/lnk") == "/etc/nc_sftp_test");
    CHECK(S_ISLNK(host->Stat("/home/user4/lnk", VFSFlags::F_NoFollow).value().mode));

    const auto listing = host->FetchDirectoryListing("/home/user4", VFSFlags::F_NoDotDot).value();
    bool found = false;
    for( unsigned i = 0; i < listing->Count(); ++i )
        if( listing->Filename(i) == "lnk" ) {
            found = true;
            CHECK(listing->IsSymlink(i));
            CHECK(listing->Symlink(i) == "/etc/nc_sftp_test");
            CHECK(listing->Size(i) == 16); // the size of the target
        }
    CHECK(found);
    REQUIRE(host->Unlink("/home/user4/lnk"));
}

TEST_CASE(PREFIX "OpenSSH: permissions and times", "[docker][openssh]")
{
    const OpenSSHEnv env;
    const auto host = env.Host();
    const auto path = "/home/user4/attrs";
    REQUIRE(easy::VFSEasyCreateEmptyFile(path, host));

    REQUIRE(host->SetPermissions(path, 0640));
    CHECK((host->Stat(path, 0).value().mode & 07777) == 0640);

    REQUIRE(host->SetTimes(path, std::nullopt, 1'000'000'000, std::nullopt, 1'100'000'000));
    const VFSStat st = host->Stat(path, 0).value();
    CHECK(st.mtime.tv_sec == 1'000'000'000);
    CHECK(st.atime.tv_sec == 1'100'000'000);

    REQUIRE(host->SetTimes(path, std::nullopt, 1'200'000'000, std::nullopt, std::nullopt));
    CHECK(host->Stat(path, 0).value().mtime.tv_sec == 1'200'000'000);
    CHECK(host->Stat(path, 0).value().atime.tv_sec == 1'100'000'000);

    REQUIRE(host->Unlink(path));
}

TEST_CASE(PREFIX "OpenSSH: chown", "[docker][openssh]")
{
    const OpenSSHEnv env;
    const auto host = std::make_shared<SFTPHost>(env.Options("nc-alias-root"));
    const auto path = "/root/chowntest";
    REQUIRE(easy::VFSEasyCreateEmptyFile(path, host));
    REQUIRE(host->SetOwnership(path, 1003, 1001));
    const VFSStat st = host->Stat(path, 0).value();
    CHECK(st.uid == 1003);
    CHECK(st.gid == 1001);
    REQUIRE(host->Unlink(path));
}

TEST_CASE(PREFIX "OpenSSH: errors are mapped", "[docker][openssh]")
{
    const OpenSSHEnv env;
    const auto host = env.Host();

    const auto missing = host->Stat("/home/user4/does-not-exist", 0);
    REQUIRE(!missing);
    CHECK(missing.error() == Error{sftp::ErrorDomain, sftp::Errors::fx_no_such_file});

    const VFSFilePtr file = host->CreateFile("/root/forbidden").value();
    const auto denied = file->Open(VFSFlags::OF_Write | VFSFlags::OF_Create | S_IRUSR | S_IWUSR);
    REQUIRE(!denied);
    CHECK(denied.error() == Error{sftp::ErrorDomain, sftp::Errors::fx_permission_denied});

    const auto listing = host->FetchDirectoryListing("/root", 0);
    REQUIRE(!listing);
    CHECK(listing.error() == Error{sftp::ErrorDomain, sftp::Errors::fx_permission_denied});

    // errors don't kill the sessions
    CHECK(host->Stat("/etc/nc_sftp_test", 0));
}

TEST_CASE(PREFIX "OpenSSH: connection failures carry the ssh diagnostics", "[docker][openssh]")
{
    const OpenSSHEnv env;
    const auto connect = [&](SFTPHostOptions _options) -> Error {
        try {
            std::ignore = std::make_shared<SFTPHost>(_options);
        } catch( const ErrorException &e ) {
            return e.error();
        }
        FAIL("connected unexpectedly");
        return Error{Error::POSIX, 0};
    };

    SECTION("wrong key")
    {
        SFTPHostOptions options = env.Options(g_Alpine_Address);
        options.user = g_Alpine_User3;
        options.port = g_Alpine_Port;
        options.keypath = env.Key("user2_rsa");
        const Error e = connect(options);
        CHECK(e == Error{sftp::ErrorDomain, sftp::Errors::authentication_failed});
        CHECK(e.LocalizedFailureReason().contains("Permission denied"));
    }
    SECTION("refused connection")
    {
        // name resolution failures are covered by the unit tests: looking up a missing name can take
        // arbitrarily long depending on the DNS setup of the machine
        SFTPHostOptions options = env.Options(g_Alpine_Address);
        options.port = 1;
        const Error e = connect(options);
        CHECK(e == Error{sftp::ErrorDomain, sftp::Errors::connect_failed});
        CHECK(e.LocalizedFailureReason().contains("Connection refused"));
    }
    SECTION("host key mismatch")
    {
        // a foreign key for the test server
        std::ofstream{env.known_hosts}
            << "[" << g_Alpine_Address << "]:" << g_Alpine_Port
            << " ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEVyr5jry9GdvxXO5IySySIWmJbyglBLfrxaorba+wfE\n";
        const Error e = connect(env.Options("nc-alias"));
        CHECK(e == Error{sftp::ErrorDomain, sftp::Errors::host_key_verification_failed});
    }
    SECTION("an option starting with a dash is not accepted as a destination")
    {
        const Error e = connect(env.Options("-oProxyCommand=false"));
        CHECK(e.Domain() == sftp::ErrorDomain);
    }
}

TEST_CASE(PREFIX "OpenSSH: remote commands for accounts and disk space", "[docker][openssh]")
{
    const OpenSSHEnv env;
    const auto host = env.Host();
    const std::expected<std::vector<VFSUser>, Error> users = host->FetchUsers();
    REQUIRE(users);
    CHECK(std::ranges::any_of(*users, [](const VFSUser &_u) { return _u.name == "user4" && _u.uid == 1003; }));
    const std::expected<std::vector<VFSGroup>, Error> groups = host->FetchGroups();
    REQUIRE(groups);
    CHECK(std::ranges::any_of(*groups, [](const VFSGroup &_g) { return _g.name == "wheel" && _g.gid == 10; }));

    const std::expected<VFSStatFS, Error> statfs = host->StatFS("/home/user4");
    REQUIRE(statfs);
    CHECK(statfs->total_bytes > 0);
    CHECK(statfs->avail_bytes <= statfs->total_bytes);
}

TEST_CASE(PREFIX "OpenSSH: concurrent operations use separate sessions", "[docker][openssh]")
{
    const OpenSSHEnv env;
    const auto host = env.Host();
    std::atomic_int ok = 0;
    const nc::base::DispatchGroup grp;
    for( int i = 0; i < 16; ++i )
        grp.Run([&] {
            if( host->Stat("/bin/sh", 0) )
                ++ok;
        });
    grp.Wait();
    CHECK(ok == 16);
}

TEST_CASE(PREFIX "OpenSSH: cancellation kills the session and the process is reaped", "[docker][openssh]")
{
    const OpenSSHEnv env;
    auto session = sftp::OpenSSHSession::Connect(env.SessionParams());
    REQUIRE(session);
    const pid_t pid = (*session)->ProcessID();
    REQUIRE(pid > 0);
    REQUIRE((*session)->Stat("/etc/nc_sftp_test", true));

    const VFSCancelChecker cancel = [] { return true; };
    {
        const sftp::CancelScope scope(**session, cancel);
        const auto rc = (*session)->Stat("/etc/nc_sftp_test", true);
        REQUIRE(!rc);
        CHECK(rc.error() == Error{Error::POSIX, ECANCELED});
    }
    CHECK(!(*session)->Alive());
    session->reset();
    CHECK(WaitUntilProcessIsGone(pid));

    // connecting can be cancelled as well
    const auto cancelled_connect = sftp::OpenSSHSession::Connect(env.SessionParams(), cancel);
    REQUIRE(!cancelled_connect);
    CHECK(cancelled_connect.error() == Error{Error::POSIX, ECANCELED});

    // the host keeps working after a cancelled listing
    const auto host = env.Host();
    const auto listing = host->FetchDirectoryListing("/usr/bin", 0, cancel);
    REQUIRE(!listing);
    CHECK(listing.error() == Error{Error::POSIX, ECANCELED});
    CHECK(host->FetchDirectoryListing("/usr/bin", 0));
}

TEST_CASE(PREFIX "OpenSSH: a dead ssh process is reported, not crashed on", "[docker][openssh]")
{
    const OpenSSHEnv env;
    auto session = sftp::OpenSSHSession::Connect(env.SessionParams());
    REQUIRE(session);
    const pid_t pid = (*session)->ProcessID();
    REQUIRE(kill(pid, SIGKILL) == 0);

    // writing into the closed pipe must neither raise SIGPIPE nor hang
    std::vector<std::byte> data(1024uz * 1024);
    const auto handle = (*session)->Open("/home/user4/never", sftp::OpenFlags::Write | sftp::OpenFlags::Create, 0600);
    REQUIRE(!handle);
    CHECK(handle.error() == Error{sftp::ErrorDomain, sftp::Errors::ssh_exited});
    CHECK(!(*session)->Alive());
    session->reset();
    CHECK(WaitUntilProcessIsGone(pid));
}

TEST_CASE(PREFIX "OpenSSH: an unresponsive server times out", "[docker][openssh]")
{
    const OpenSSHEnv env;
    sftp::OpenSSHSession::Params params = env.SessionParams();
    params.timeout = std::chrono::milliseconds(1500);
    auto session = sftp::OpenSSHSession::Connect(params);
    REQUIRE(session);
    const pid_t pid = (*session)->ProcessID();
    REQUIRE(kill(pid, SIGSTOP) == 0); // ssh stops moving data
    const auto rc = (*session)->Stat("/etc/nc_sftp_test", true);
    kill(pid, SIGCONT);
    REQUIRE(!rc);
    CHECK(rc.error() == Error{sftp::ErrorDomain, sftp::Errors::ssh_timeout});
    session->reset();
    CHECK(WaitUntilProcessIsGone(pid));
}

TEST_CASE(PREFIX "OpenSSH: a running shared connection is used", "[docker][openssh]")
{
    const OpenSSHEnv env;
    const auto socket = env.dir.directory / "cm";
    const std::string ssh = "/usr/bin/ssh -F '" + env.config.native() + "' -o ControlPath='" + socket.native() + "' ";
    // a master started outside, e.g. by the user's own ssh with ControlMaster/ControlPersist
    REQUIRE(std::system((ssh + "-o ControlMaster=yes -o ControlPersist=60 -fN nc-alias").c_str()) == 0);
    const auto stop_master =
        at_scope_end([&] { std::ignore = std::system((ssh + "-O exit nc-alias 2>/dev/null").c_str()); });
    REQUIRE(std::filesystem::exists(socket));

    // New logins are impossible now as the only key is gone, so everything below goes through the master.
    std::filesystem::remove(env.Key("user4_ed25519"));
    SFTPHostOptions options = env.Options("nc-alias");
    options.ssh_arguments.insert(options.ssh_arguments.end(), {"-o", "ControlPath=" + socket.native()});
    const auto host = std::make_shared<SFTPHost>(options);
    std::vector<VFSFilePtr> files;
    for( int i = 0; i < 3; ++i ) { // keep sessions busy so that new ones are spawned
        files.push_back(host->CreateFile("/etc/nc_sftp_test").value());
        REQUIRE(files.back()->Open(VFSFlags::OF_Read));
    }
    CHECK(host->FetchUsers());
}

TEST_CASE(PREFIX "OpenSSH: a pooled session whose ssh died is replaced", "[docker][openssh]")
{
    const OpenSSHEnv env;
    const auto host = env.Host();
    REQUIRE(host->Stat("/etc/nc_sftp_test", 0)); // a session is now idle in the pool

    // kill every ssh started by this test process, like a server dropping idle connections
    std::vector<pid_t> children(256);
    const int bytes = proc_listpids(PROC_PPID_ONLY,
                                    static_cast<uint32_t>(getpid()),
                                    children.data(),
                                    static_cast<int>(children.size() * sizeof(pid_t)));
    REQUIRE(bytes > 0);
    children.resize(static_cast<size_t>(bytes) / sizeof(pid_t));
    int killed = 0;
    for( const pid_t pid : children ) {
        char path[PROC_PIDPATHINFO_MAXSIZE] = {};
        if( pid > 0 && proc_pidpath(pid, path, sizeof(path)) > 0 && std::string_view(path) == "/usr/bin/ssh" ) {
            kill(pid, SIGKILL);
            ++killed;
        }
    }
    REQUIRE(killed > 0);
    std::this_thread::sleep_for(std::chrono::milliseconds(100)); // let the kernel close the pipes

    // the dead session is not handed out again: the next operation just works
    CHECK(host->Stat("/etc/nc_sftp_test", 0));
}

//==================================================================================================
// The OpenSSH engine: passwords, passphrases and questions through SSH_ASKPASS

namespace {

// Installs an interactive askpass handler for the duration of a test.
struct ScopedAskpassHandler {
    std::mutex lock;
    std::vector<sftp::AskpassRequest> requests;
    explicit ScopedAskpassHandler(std::function<std::optional<std::string>(const sftp::AskpassRequest &)> _f)
    {
        sftp::SetInteractiveAskpassHandler([this, f = std::move(_f)](const sftp::AskpassRequest &_r) {
            {
                const auto guard = std::lock_guard{lock};
                requests.push_back(_r);
            }
            return f(_r);
        });
    }
    ~ScopedAskpassHandler() { sftp::SetInteractiveAskpassHandler(nullptr); }
    size_t Count()
    {
        const auto guard = std::lock_guard{lock};
        return requests.size();
    }
};

// Connections started on the main thread never show prompts, so interactive cases connect from elsewhere.
std::expected<std::shared_ptr<SFTPHost>, Error> ConnectOffMainThread(const SFTPHostOptions &_options)
{
    std::expected<std::shared_ptr<SFTPHost>, Error> result = std::unexpected(Error{Error::POSIX, EINVAL});
    std::thread([&] {
        try {
            result = std::make_shared<SFTPHost>(_options);
        } catch( const ErrorException &e ) {
            result = std::unexpected(e.error());
        }
    }).join();
    return result;
}

} // namespace

TEST_CASE(PREFIX "OpenSSH: the stored password is used", "[docker][openssh]")
{
    const OpenSSHEnv env;
    SFTPHostOptions options = env.Options(g_Alpine_Address);
    options.port = g_Alpine_Port;
    options.user = g_Alpine_User1;
    options.passwd = g_Alpine_User1Passwd;
    const auto host = std::make_shared<SFTPHost>(options);
    CHECK(host->HomeDir() == "/home/user1");
    TestAlpineLayoutWithHost(*host);
}

TEST_CASE(PREFIX "OpenSSH: password for an SFTP-only account", "[docker][openssh]")
{
    const OpenSSHEnv env;
    SFTPHostOptions options = env.Options(g_Alpine_Address);
    options.port = g_Alpine_Port;
    options.user = g_Alpine_User6;
    options.passwd = g_Alpine_User6Passwd;
    const auto host = std::make_shared<SFTPHost>(options);
    CHECK(host->HomeDir() == "/home/user6");
    TestAlpineLayoutWithHost(*host);
}

TEST_CASE(PREFIX "OpenSSH: the stored passphrase unlocks a protected key", "[docker][openssh]")
{
    const OpenSSHEnv env;
    SFTPHostOptions options = env.Options(g_Alpine_Address);
    options.port = g_Alpine_Port;
    options.user = g_Alpine_User9;
    options.keypath = env.Key("user9_ed25519");
    options.passwd = g_Alpine_User9Passwd;
    const auto host = std::make_shared<SFTPHost>(options);
    CHECK(host->HomeDir() == "/home/user9");
}

TEST_CASE(PREFIX "OpenSSH: a key passphrase is never sent as a password", "[docker][openssh]")
{
    // user7's key file is not accepted for user2's key, so ssh falls back to password authentication.
    // The stored secret is user7's account password, which would let it in if it were (wrongly) used.
    const OpenSSHEnv env;
    SFTPHostOptions options = env.Options(g_Alpine_Address);
    options.port = g_Alpine_Port;
    options.user = g_Alpine_User7;
    options.keypath = env.Key("user2_rsa");
    options.passwd = "_key_auth_only_7!";
    const auto host = ConnectOffMainThread(options);
    REQUIRE(!host);
    CHECK(host.error() == Error{sftp::ErrorDomain, sftp::Errors::authentication_failed});
}

TEST_CASE(PREFIX "OpenSSH: a wrong password fails instead of hanging", "[docker][openssh]")
{
    const OpenSSHEnv env;
    SFTPHostOptions options = env.Options(g_Alpine_Address);
    options.port = g_Alpine_Port;
    options.user = g_Alpine_User1;
    options.passwd = "wrong password";
    const auto started = std::chrono::steady_clock::now();
    const auto host = ConnectOffMainThread(options); // no interactive handler is installed
    REQUIRE(!host);
    CHECK(host.error() == Error{sftp::ErrorDomain, sftp::Errors::authentication_failed});
    CHECK(std::chrono::steady_clock::now() - started < std::chrono::seconds(30));
}

TEST_CASE(PREFIX "OpenSSH: the user is asked when nothing is stored", "[docker][openssh]")
{
    const OpenSSHEnv env;
    ScopedAskpassHandler handler([](const sftp::AskpassRequest &_r) -> std::optional<std::string> {
        if( sftp::ClassifyPrompt(_r.prompt).category == sftp::PromptCategory::Password )
            return g_Alpine_User1Passwd;
        return std::nullopt;
    });
    SFTPHostOptions options = env.Options(g_Alpine_Address);
    options.port = g_Alpine_Port;
    options.user = g_Alpine_User1;
    const auto host = ConnectOffMainThread(options);
    REQUIRE(host);
    CHECK((*host)->HomeDir() == "/home/user1");
    REQUIRE(handler.Count() == 1);
    CHECK(handler.requests[0].prompt.contains("password"));
    CHECK(handler.requests[0].destination == g_Alpine_Address);
    CHECK(handler.requests[0].attempt == 1);

    // further ssh processes (here: remote commands) reuse the typed answer instead of asking again
    std::thread([&] { CHECK((*host)->FetchUsers()); }).join();
    CHECK(handler.Count() == 1);
}

TEST_CASE(PREFIX "OpenSSH: nobody is asked for connections started on the main thread", "[docker][openssh]")
{
    const OpenSSHEnv env;
    ScopedAskpassHandler handler([](const sftp::AskpassRequest &) { return std::optional<std::string>{"x"}; });
    SFTPHostOptions options = env.Options(g_Alpine_Address);
    options.port = g_Alpine_Port;
    options.user = g_Alpine_User1;
    REQUIRE(pthread_main_np() != 0);
    CHECK_THROWS_AS(std::make_shared<SFTPHost>(options), ErrorException);
    CHECK(handler.Count() == 0);
}

TEST_CASE(PREFIX "OpenSSH: a connection without prompts never asks", "[docker][openssh]")
{
    const OpenSSHEnv env;
    ScopedAskpassHandler handler([](const sftp::AskpassRequest &) { return std::optional<std::string>{"x"}; });
    SFTPHostOptions options = env.Options(g_Alpine_Address);
    options.port = g_Alpine_Port;
    options.user = g_Alpine_User1;
    options.interactive = false;
    CHECK(!ConnectOffMainThread(options));
    CHECK(handler.Count() == 0);

    options.passwd = g_Alpine_User1Passwd; // the stored password still works
    CHECK(ConnectOffMainThread(options));
    CHECK(handler.Count() == 0);
}

TEST_CASE(PREFIX "OpenSSH: a cancelled OS detection is tried again", "[docker][openssh]")
{
    const OpenSSHEnv env;
    const auto host = env.Host();
    const auto cancelled = host->FetchUsers([] { return true; });
    REQUIRE(!cancelled);
    CHECK(cancelled.error() == Error{Error::POSIX, ECANCELED});
    const auto users = host->FetchUsers();
    REQUIRE(users);
    CHECK(!users->empty());
}

TEST_CASE(PREFIX "OpenSSH: an unknown host key is confirmed by the user", "[docker][openssh]")
{
    const OpenSSHEnv env;
    SFTPHostOptions options = env.Options("nc-alias");
    // a command line option wins over the "accept-new" of the test configuration
    options.ssh_arguments.insert(options.ssh_arguments.end(), {"-o", "StrictHostKeyChecking=ask"});

    SECTION("accepted")
    {
        ScopedAskpassHandler handler([](const sftp::AskpassRequest &_r) -> std::optional<std::string> {
            return sftp::ClassifyPrompt(_r.prompt).category == sftp::PromptCategory::HostKey
                       ? std::optional<std::string>{"yes"}
                       : std::nullopt;
        });
        const auto host = ConnectOffMainThread(options);
        REQUIRE(host);
        REQUIRE(handler.Count() == 1);
        CHECK(handler.requests[0].prompt.contains("fingerprint"));
        CHECK(std::filesystem::file_size(env.known_hosts) > 0);
    }
    SECTION("declined")
    {
        ScopedAskpassHandler handler([](const sftp::AskpassRequest &) { return std::optional<std::string>{"no"}; });
        const auto host = ConnectOffMainThread(options);
        REQUIRE(!host);
        CHECK(host.error() == Error{sftp::ErrorDomain, sftp::Errors::host_key_verification_failed});
        CHECK(std::filesystem::file_size(env.known_hosts) == 0);
    }
}

TEST_CASE(PREFIX "OpenSSH: a ProxyJump hop never gets the stored password", "[docker][openssh]")
{
    // The hop is the same password-only account, so its ssh asks exactly what the destination's one asks.
    const OpenSSHEnv env;
    {
        std::ofstream cfg{env.config, std::ios::app};
        cfg << "Host nc-hop\n"
            << "    HostName " << g_Alpine_Address << "\n"
            << "    Port " << g_Alpine_Port << "\n"
            << "    User " << g_Alpine_User1 << "\n";
    }
    SFTPHostOptions options = env.Options(g_Alpine_Address);
    options.port = g_Alpine_Port;
    options.user = g_Alpine_User1;
    options.passwd = g_Alpine_User1Passwd;
    // like ProxyJump, but through a remote command: the test server doesn't allow TCP forwarding
    options.ssh_arguments.insert(
        options.ssh_arguments.end(),
        {"-o", "ProxyCommand=/usr/bin/ssh -F " + env.config.native() + " nc-hop nc 127.0.0.1 22"});

    SECTION("the user is asked for the hop")
    {
        ScopedAskpassHandler handler([](const sftp::AskpassRequest &) -> std::optional<std::string> {
            return g_Alpine_User1Passwd; // the user types the hop's password
        });
        const auto host = ConnectOffMainThread(options);
        if( !host )
            FAIL(host.error().Description());
        CHECK((*host)->HomeDir() == "/home/user1");
        REQUIRE(handler.Count() == 1);
        CHECK(handler.requests[0].prompt.contains("password"));
        CHECK(!handler.requests[0].from_destination);
        CHECK(handler.requests[0].attempt == 1);
    }
    SECTION("nobody to ask: the hop fails")
    {
        const auto host = ConnectOffMainThread(options);
        CHECK(!host);
    }
}

TEST_CASE(PREFIX "OpenSSH: cancelling a connection closes its open question", "[docker][openssh]")
{
    const OpenSSHEnv env;
    std::atomic_bool asking = false;
    std::atomic_bool saw_abandoned = false;
    ScopedAskpassHandler handler([&](const sftp::AskpassRequest &_r) -> std::optional<std::string> {
        asking = true;
        // a dialog that waits for the user, who never answers
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{30};
        while( !_r.IsAbandoned() && std::chrono::steady_clock::now() < deadline )
            std::this_thread::sleep_for(std::chrono::milliseconds{10});
        saw_abandoned = _r.IsAbandoned();
        return std::nullopt;
    });
    SFTPHostOptions options = env.Options(g_Alpine_Address);
    options.port = g_Alpine_Port;
    options.user = g_Alpine_User1;

    std::atomic_bool cancel = false;
    std::expected<std::shared_ptr<SFTPHost>, Error> result = std::unexpected(Error{Error::POSIX, EINVAL});
    std::thread connecting([&] {
        try {
            result = std::make_shared<SFTPHost>(options, [&] { return cancel.load(); });
        } catch( const ErrorException &e ) {
            result = std::unexpected(e.error());
        }
    });
    for( int i = 0; i < 1000 && !asking; ++i )
        std::this_thread::sleep_for(std::chrono::milliseconds{10});
    REQUIRE(asking);
    const auto cancelled_at = std::chrono::steady_clock::now();
    cancel = true;
    connecting.join();
    CHECK(std::chrono::steady_clock::now() - cancelled_at < std::chrono::seconds{5});
    REQUIRE(!result);
    CHECK(result.error() == Error{Error::POSIX, ECANCELED});
    for( int i = 0; i < 500 && !saw_abandoned; ++i )
        std::this_thread::sleep_for(std::chrono::milliseconds{10});
    CHECK(saw_abandoned);
}

//==================================================================================================
// Throughput of both engines, run explicitly with: VFSIT "[sftp-perf]"
// Writes and reads back a 100 MB file with 2 MB buffers, the buffer size of the copying operation.

TEST_CASE("SFTP throughput of the engines", "[.][docker][sftp-perf]")
{
    const OpenSSHEnv env;
    constexpr size_t size = 100uz * 1024 * 1024;
    constexpr size_t buffer = 2uz * 1024 * 1024;
    const std::vector<std::byte> data = RandomBytes(size, 7);
    std::vector<std::byte> back(size);

    const auto measure = [&](const char *_name, const std::shared_ptr<SFTPHost> &_host) {
        const std::string path = _host->HomeDir() + "/perf.bin";
        for( int round = 0; round < 3; ++round ) {
            const auto t0 = std::chrono::steady_clock::now();
            {
                const VFSFilePtr file = _host->CreateFile(path).value();
                REQUIRE(
                    file->Open(VFSFlags::OF_Write | VFSFlags::OF_Create | VFSFlags::OF_Truncate | S_IRUSR | S_IWUSR));
                for( size_t off = 0; off < size; ) {
                    const auto rc = file->Write(data.data() + off, std::min(buffer, size - off));
                    REQUIRE(rc);
                    REQUIRE(*rc > 0);
                    off += *rc;
                }
                REQUIRE(file->Close());
            }
            const auto t1 = std::chrono::steady_clock::now();
            {
                const VFSFilePtr file = _host->CreateFile(path).value();
                REQUIRE(file->Open(VFSFlags::OF_Read));
                size_t off = 0;
                while( off < size ) {
                    const auto rc = file->Read(back.data() + off, std::min(buffer, size - off));
                    REQUIRE(rc);
                    if( *rc == 0 )
                        break;
                    off += *rc;
                }
                REQUIRE(off == size);
            }
            const auto t2 = std::chrono::steady_clock::now();
            CHECK(back == data);
            const auto mbps = [&](auto _d) { return 100.0 / std::chrono::duration<double>(_d).count(); };
            std::cout << _name << " round " << round << ": write " << mbps(t1 - t0) << " MB/s, read " << mbps(t2 - t1)
                      << " MB/s\n";
        }
        REQUIRE(_host->Unlink(path));
    };

    const auto libssh2 = std::make_shared<SFTPHost>(
        g_Alpine_Address, g_Alpine_User4, "", env.Key("user4_ed25519"), g_Alpine_Port, "", SFTPEngine::LibSSH2);
    measure("libssh2", libssh2);
    measure("OpenSSH", env.Host());
}
