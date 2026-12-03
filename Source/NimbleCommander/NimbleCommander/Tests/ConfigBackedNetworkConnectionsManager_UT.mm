// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <Config/ConfigImpl.h>
#include <Config/NonPersistentOverwritesStorage.h>
#include <Config/RapidJSON.h>
#include <NimbleCommander/Core/ConfigBackedNetworkConnectionsManager.h>
#include <Utility/NativeFSManager.h>
#include <future>

#define PREFIX "ConfigBackedNetworkConnectionsManager "

using nc::base::UUID;
using nc::config::ConfigImpl;
using nc::config::NonPersistentOverwritesStorage;
using nc::panel::NetworkConnectionsManager;

namespace {

class StubNativeFSManager final : public nc::utility::NativeFSManager
{
public:
    [[nodiscard]] std::vector<Info> Volumes() const override { return {}; }
    [[nodiscard]] Info VolumeFromFD(int /*_fd*/) const noexcept override { return nullptr; }
    [[nodiscard]] Info VolumeFromPath(std::string_view /*_path*/) const noexcept override { return nullptr; }
    [[nodiscard]] Info VolumeFromPathFast(std::string_view /*_path*/) const noexcept override { return nullptr; }
    [[nodiscard]] Info VolumeFromMountPoint(std::string_view /*_mount_point*/) const noexcept override
    {
        return nullptr;
    }
    void UpdateSpaceInformation(const Info & /*_volume*/) override {}
    void EjectVolumeContainingPath(const std::string & /*_path*/) override {}
    bool IsVolumeContainingPathEjectable(const std::string & /*_path*/) override { return false; }
};

const auto g_EmptyNetworkConfigJSON = R"({
    "connections": [],
    "mostRecentlyUsed": []
})";

NetworkConnectionsManager::Connection MakeFTP(const std::string &_title, const std::string &_host, long _port = 21)
{
    NetworkConnectionsManager::FTP c;
    c.uuid = NetworkConnectionsManager::MakeUUID();
    c.title = _title;
    c.user = "ftpuser";
    c.host = _host;
    c.path = "/pub";
    c.port = _port;
    c.active = true;
    return NetworkConnectionsManager::Connection{std::move(c)};
}

NetworkConnectionsManager::Connection MakeSFTP(const std::string &_title, const std::string &_host)
{
    NetworkConnectionsManager::SFTP c;
    c.uuid = NetworkConnectionsManager::MakeUUID();
    c.title = _title;
    c.user = "sshuser";
    c.host = _host;
    c.keypath = "/Users/test/.ssh/id_ed25519";
    c.port = 2222;
    return NetworkConnectionsManager::Connection{std::move(c)};
}

NetworkConnectionsManager::Connection MakeLANShare(const std::string &_title, const std::string &_host)
{
    NetworkConnectionsManager::LANShare c;
    c.uuid = NetworkConnectionsManager::MakeUUID();
    c.title = _title;
    c.user = "smbuser";
    c.host = _host;
    c.share = "media";
    c.mountpoint = "/Volumes/media";
    c.proto = NetworkConnectionsManager::LANShare::Protocol::SMB;
    return NetworkConnectionsManager::Connection{std::move(c)};
}

NetworkConnectionsManager::Connection MakeWebDAV(const std::string &_title, const std::string &_host)
{
    NetworkConnectionsManager::WebDAV c;
    c.uuid = NetworkConnectionsManager::MakeUUID();
    c.title = _title;
    c.user = "davuser";
    c.host = _host;
    c.path = "remote.php/dav";
    c.port = 8443;
    c.https = true;
    return NetworkConnectionsManager::Connection{std::move(c)};
}

} // namespace

TEST_CASE(PREFIX "inserts, updates, looks up, and filters connections by type")
{
    ConfigImpl config{g_EmptyNetworkConfigJSON, std::make_shared<NonPersistentOverwritesStorage>("")};
    StubNativeFSManager fs_man;
    ConfigBackedNetworkConnectionsManager mgr{config, fs_man};

    const auto ftp = MakeFTP("My FTP", "ftp.example.com");
    const auto sftp = MakeSFTP("My SFTP", "sftp.example.com");
    const auto lan = MakeLANShare("My NAS", "nas.local");
    const auto dav = MakeWebDAV("My DAV", "dav.example.com");

    mgr.InsertConnection(ftp);
    mgr.InsertConnection(sftp);
    mgr.InsertConnection(lan);
    mgr.InsertConnection(dav);

    CHECK(mgr.AllConnectionsByMRU().size() == 4);
    CHECK(mgr.FTPConnectionsByMRU().size() == 1);
    CHECK(mgr.SFTPConnectionsByMRU().size() == 1);
    CHECK(mgr.LANShareConnectionsByMRU().size() == 1);

    REQUIRE(mgr.ConnectionByUUID(ftp.Uuid()).has_value());
    CHECK(*mgr.ConnectionByUUID(ftp.Uuid()) == ftp);
    CHECK_FALSE(mgr.ConnectionByUUID(NetworkConnectionsManager::MakeUUID()).has_value());

    // Updating an existing UUID replaces in place without growing the list.
    auto updated_ftp = ftp.Get<NetworkConnectionsManager::FTP>();
    updated_ftp.title = "Renamed FTP";
    updated_ftp.port = 2121;
    mgr.InsertConnection(NetworkConnectionsManager::Connection{updated_ftp});

    CHECK(mgr.AllConnectionsByMRU().size() == 4);
    const auto fetched = mgr.ConnectionByUUID(ftp.Uuid());
    REQUIRE(fetched.has_value());
    CHECK(fetched->Title() == "Renamed FTP");
    CHECK(fetched->Get<NetworkConnectionsManager::FTP>().port == 2121);
}

TEST_CASE(PREFIX "tracks MRU ordering and removes deleted connections from MRU")
{
    ConfigImpl config{g_EmptyNetworkConfigJSON, std::make_shared<NonPersistentOverwritesStorage>("")};
    StubNativeFSManager fs_man;
    ConfigBackedNetworkConnectionsManager mgr{config, fs_man};

    const auto c1 = MakeFTP("First", "one.example.com");
    const auto c2 = MakeFTP("Second", "two.example.com");
    const auto c3 = MakeFTP("Third", "three.example.com");
    mgr.InsertConnection(c1);
    mgr.InsertConnection(c2);
    mgr.InsertConnection(c3);

    mgr.ReportUsage(c1);
    mgr.ReportUsage(c3);
    mgr.ReportUsage(c2);
    mgr.ReportUsage(c3); // promote c3 back to front: c3, c2, c1

    const auto ordered = mgr.FTPConnectionsByMRU();
    REQUIRE(ordered.size() == 3);
    CHECK(ordered[0].Uuid() == c3.Uuid());
    CHECK(ordered[1].Uuid() == c2.Uuid());
    CHECK(ordered[2].Uuid() == c1.Uuid());

    mgr.RemoveConnection(c2);
    const auto after_remove = mgr.FTPConnectionsByMRU();
    REQUIRE(after_remove.size() == 2);
    CHECK(after_remove[0].Uuid() == c3.Uuid());
    CHECK(after_remove[1].Uuid() == c1.Uuid());
    CHECK_FALSE(mgr.ConnectionByUUID(c2.Uuid()).has_value());
}

TEST_CASE(PREFIX "round-trips all connection types and MRU through Config")
{
    ConfigImpl config{g_EmptyNetworkConfigJSON, std::make_shared<NonPersistentOverwritesStorage>("")};
    StubNativeFSManager fs_man;

    const auto ftp = MakeFTP("FTP", "ftp.example.com", 2121);
    const auto sftp = MakeSFTP("SFTP", "sftp.example.com");
    const auto lan = MakeLANShare("NAS", "nas.local");
    const auto dav = MakeWebDAV("WebDAV", "dav.example.com");

    {
        ConfigBackedNetworkConnectionsManager writer{config, fs_man};
        writer.InsertConnection(ftp);
        writer.InsertConnection(sftp);
        writer.InsertConnection(lan);
        writer.InsertConnection(dav);
        writer.ReportUsage(ftp);
        writer.ReportUsage(dav);
        // Destructor drains m_SaveQueue so all writes land in config before reload.
    }

    ConfigBackedNetworkConnectionsManager reader{config, fs_man};
    const auto all = reader.AllConnectionsByMRU();
    REQUIRE(all.size() == 4);
    CHECK(all[0] == dav);
    CHECK(all[1] == ftp);

    REQUIRE(reader.ConnectionByUUID(ftp.Uuid()) == ftp);
    REQUIRE(reader.ConnectionByUUID(sftp.Uuid()) == sftp);
    REQUIRE(reader.ConnectionByUUID(lan.Uuid()) == lan);
    REQUIRE(reader.ConnectionByUUID(dav.Uuid()) == dav);
}

TEST_CASE(PREFIX "skips malformed or unknown connection entries in Config")
{
    const auto dirty_json = R"({
        "connections": [
            "not-an-object",
            { "type": "ftp", "title": "missing fields", "uuid": "00000000-0000-0000-0000-000000000001" },
            { "type": "ftp", "title": "bad uuid", "uuid": "not-a-uuid", "user": "u", "host": "h", "path": "/", "port": 21 },
            { "type": "unknown_proto", "title": "Unknown", "uuid": "11111111-1111-1111-1111-111111111111" },
            { "type": "ftp", "title": "Valid", "uuid": "22222222-2222-2222-2222-222222222222", "user": "u", "host": "h", "path": "/", "port": 21 }
        ],
        "mostRecentlyUsed": ["not-a-uuid", "22222222-2222-2222-2222-222222222222"]
    })";
    ConfigImpl config{dirty_json, std::make_shared<NonPersistentOverwritesStorage>("")};
    StubNativeFSManager fs_man;
    ConfigBackedNetworkConnectionsManager mgr{config, fs_man};

    const auto all = mgr.AllConnectionsByMRU();
    REQUIRE(all.size() == 1);
    CHECK(all[0].Title() == "Valid");
    CHECK(all[0].Uuid() == *UUID::FromString("22222222-2222-2222-2222-222222222222"));
}

TEST_CASE(PREFIX "rapid destruction after mutations does not use-after-free")
{
    ConfigImpl config{g_EmptyNetworkConfigJSON, std::make_shared<NonPersistentOverwritesStorage>("")};
    StubNativeFSManager fs_man;
    for( int i = 0; i < 20; ++i ) {
        ConfigBackedNetworkConnectionsManager mgr{config, fs_man};
        const auto c = MakeFTP("Tmp " + std::to_string(i), "host.local");
        mgr.InsertConnection(c);
        mgr.ReportUsage(c);
        mgr.RemoveConnection(c);
    }
    CHECK(config.Get("connections").IsArray());
}

TEST_CASE(PREFIX "SFTP connections saved before the engine choice use OpenSSH")
{
    const auto old_json = R"({
        "connections": [
            { "type": "sftp", "title": "Old", "uuid": "33333333-3333-3333-3333-333333333333",
              "user": "joe", "host": "example.com", "keypath": "/Users/joe/.ssh/id_rsa", "port": 22 },
            { "type": "sftp", "title": "Legacy", "uuid": "44444444-4444-4444-4444-444444444444",
              "user": "joe", "host": "example.com", "keypath": "", "port": 22, "engine": "libssh2" },
            { "type": "sftp", "title": "Unknown engine", "uuid": "55555555-5555-5555-5555-555555555555",
              "user": "", "host": "alias", "keypath": "", "port": 0, "engine": "something-new" }
        ],
        "mostRecentlyUsed": []
    })";
    ConfigImpl config{old_json, std::make_shared<NonPersistentOverwritesStorage>("")};
    StubNativeFSManager fs_man;
    ConfigBackedNetworkConnectionsManager mgr{config, fs_man};

    const auto old = mgr.ConnectionByUUID(*UUID::FromString("33333333-3333-3333-3333-333333333333"));
    REQUIRE(old);
    REQUIRE(old->IsType<NetworkConnectionsManager::SFTP>());
    CHECK(old->Get<NetworkConnectionsManager::SFTP>().builtin_ssh == false);
    CHECK(old->Get<NetworkConnectionsManager::SFTP>().port == 22);

    const auto legacy = mgr.ConnectionByUUID(*UUID::FromString("44444444-4444-4444-4444-444444444444"));
    REQUIRE(legacy);
    CHECK(legacy->Get<NetworkConnectionsManager::SFTP>().builtin_ssh == true);

    const auto unknown = mgr.ConnectionByUUID(*UUID::FromString("55555555-5555-5555-5555-555555555555"));
    REQUIRE(unknown);
    CHECK(unknown->Get<NetworkConnectionsManager::SFTP>().builtin_ssh == false);
}

TEST_CASE(PREFIX "SFTP engine and optional fields round-trip through Config")
{
    ConfigImpl config{g_EmptyNetworkConfigJSON, std::make_shared<NonPersistentOverwritesStorage>("")};
    StubNativeFSManager fs_man;

    NetworkConnectionsManager::SFTP alias;
    alias.uuid = NetworkConnectionsManager::MakeUUID();
    alias.title = "Alias";
    alias.host = "my-alias"; // user, key and port are left to the ssh config
    const NetworkConnectionsManager::Connection alias_conn{alias};

    auto legacy = alias;
    legacy.uuid = NetworkConnectionsManager::MakeUUID();
    legacy.builtin_ssh = true;
    legacy.user = "joe";
    legacy.port = 22;
    const NetworkConnectionsManager::Connection legacy_conn{legacy};

    {
        ConfigBackedNetworkConnectionsManager writer{config, fs_man};
        writer.InsertConnection(alias_conn);
        writer.InsertConnection(legacy_conn);
    }
    ConfigBackedNetworkConnectionsManager reader{config, fs_man};
    CHECK(reader.ConnectionByUUID(alias.uuid) == alias_conn);
    CHECK(reader.ConnectionByUUID(legacy.uuid) == legacy_conn);
    CHECK(reader.ConnectionByUUID(alias.uuid) != reader.ConnectionByUUID(legacy.uuid));

    CHECK(NetworkConnectionsManager::MakeConnectionPath(alias_conn) == "sftp://my-alias");
    CHECK(NetworkConnectionsManager::MakeConnectionPath(legacy_conn) == "sftp://joe@my-alias");
    CHECK(NetworkConnectionsManager::NeedsPasswordBeforeConnecting(alias_conn) == false);
    CHECK(NetworkConnectionsManager::NeedsPasswordBeforeConnecting(legacy_conn) == true);
}

TEST_CASE(PREFIX "a sandboxed process always uses the built-in SSH and needs the password up front")
{
    NetworkConnectionsManager::SFTP sftp;
    sftp.host = "my-alias";
    const NetworkConnectionsManager::Connection openssh{sftp};
    CHECK(!NetworkConnectionsManager::UsesBuiltinSSH(sftp, false));
    CHECK(NetworkConnectionsManager::UsesBuiltinSSH(sftp, true));
    CHECK(!NetworkConnectionsManager::NeedsPasswordBeforeConnecting(openssh, false));
    CHECK(NetworkConnectionsManager::NeedsPasswordBeforeConnecting(openssh, true));

    sftp.builtin_ssh = true;
    const NetworkConnectionsManager::Connection builtin{sftp};
    CHECK(NetworkConnectionsManager::NeedsPasswordBeforeConnecting(builtin, false));
    CHECK(NetworkConnectionsManager::NeedsPasswordBeforeConnecting(builtin, true));

    NetworkConnectionsManager::FTP ftp;
    CHECK(NetworkConnectionsManager::NeedsPasswordBeforeConnecting(NetworkConnectionsManager::Connection{ftp}, false));
}

TEST_CASE(PREFIX "an empty password is saved only for connections that need one")
{
    NetworkConnectionsManager::SFTP sftp;
    sftp.host = "my-alias";
    const NetworkConnectionsManager::Connection openssh{sftp};
    CHECK(!NetworkConnectionsManager::ShouldSavePassword(openssh, ""));
    CHECK(NetworkConnectionsManager::ShouldSavePassword(openssh, "pw"));

    sftp.builtin_ssh = true;
    CHECK(NetworkConnectionsManager::ShouldSavePassword(NetworkConnectionsManager::Connection{sftp}, ""));
    NetworkConnectionsManager::FTP ftp;
    CHECK(NetworkConnectionsManager::ShouldSavePassword(NetworkConnectionsManager::Connection{ftp}, ""));
}

TEST_CASE(PREFIX "editing an OpenSSH connection only clears the same Keychain target")
{
    NetworkConnectionsManager::SFTP sftp;
    sftp.host = "old-host";
    sftp.user = "user";
    const NetworkConnectionsManager::Connection previous{sftp};
    CHECK(NetworkConnectionsManager::ShouldUpdateEditedPassword(previous, "pw", previous, ""));
    CHECK_FALSE(NetworkConnectionsManager::ShouldUpdateEditedPassword(previous, "", previous, ""));

    sftp.title = "Renamed";
    CHECK(NetworkConnectionsManager::ShouldUpdateEditedPassword(
        previous, "pw", NetworkConnectionsManager::Connection{sftp}, ""));
    sftp.host = "new-host";
    const NetworkConnectionsManager::Connection changed_host{sftp};
    CHECK_FALSE(NetworkConnectionsManager::ShouldUpdateEditedPassword(previous, "pw", changed_host, ""));
    CHECK(NetworkConnectionsManager::ShouldUpdateEditedPassword(previous, "pw", changed_host, "new-pw"));
}

TEST_CASE(PREFIX "simultaneous OpenSSH restores share a single host creation")
{
    using namespace std::chrono_literals;
    struct Manager final : ConfigBackedNetworkConnectionsManager {
        using ConfigBackedNetworkConnectionsManager::ConfigBackedNetworkConnectionsManager;
        std::promise<void> started;
        std::promise<void> second_read;
        std::promise<void> finish;
        std::shared_future<void> ready = finish.get_future();
        std::atomic_int opens{0};
        std::atomic_int reads{0};

        bool GetPassword(const Connection & /*_conn*/, std::string &_password) override
        {
            _password = "test-password";
            if( ++reads == 2 )
                second_read.set_value();
            return true;
        }

        VFSHostPtr
        CreateSFTPHost(const SFTP & /*_sftp*/, const std::string & /*_passwd*/, bool /*_interactive*/) override
        {
            if( ++opens == 1 )
                started.set_value();
            ready.wait_for(5s);
            return std::make_shared<VFSHost>("", nullptr, "restored-sftp-test");
        }
    };

    ConfigImpl config{g_EmptyNetworkConfigJSON, std::make_shared<NonPersistentOverwritesStorage>("")};
    StubNativeFSManager fs_man;
    Manager mgr{config, fs_man};
    const auto connection = MakeSFTP("Shared", "test-alias");
    auto first = std::async(std::launch::async, [&] { return mgr.SpawnHostFromConnection(connection); });
    REQUIRE(mgr.started.get_future().wait_for(5s) == std::future_status::ready);
    auto second = std::async(std::launch::async, [&] { return mgr.SpawnHostFromConnection(connection); });
    const auto read = mgr.second_read.get_future().wait_for(5s);
    const auto waiting = second.wait_for(100ms);
    mgr.finish.set_value();
    REQUIRE(read == std::future_status::ready);
    CHECK(waiting == std::future_status::timeout);
    CHECK(first.get() == second.get());
    CHECK(mgr.opens == 1);
    CHECK(mgr.SpawnHostFromConnection(connection));
    CHECK(mgr.opens == 2); // completed opens hold no cached credentials
}
