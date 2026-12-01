// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <Config/ConfigImpl.h>
#include <Config/NonPersistentOverwritesStorage.h>
#include <Config/RapidJSON.h>
#include <NimbleCommander/Core/ConfigBackedNetworkConnectionsManager.h>
#include <NimbleCommander/States/FilePanels/PanelDataPersistency.h>
#include <Utility/FSEventsFileUpdateImpl.h>
#include <Utility/NativeFSManagerImpl.h>
#include <VFS/Native.h>
#include <VFS/PS.h>

#define PREFIX "nc::panel::PanelDataPersistency "

using nc::config::ConfigImpl;
using nc::config::NonPersistentOverwritesStorage;
using nc::panel::NetworkConnectionsManager;
using nc::panel::PanelDataPersistency;
using nc::panel::PersistentLocation;

namespace {

const auto g_EmptyNetworkConfigJSON = R"({
    "connections": [],
    "mostRecentlyUsed": []
})";

nc::config::Value ParseJSON(const char *_json)
{
    rapidjson::Document doc;
    REQUIRE_FALSE(doc.Parse(_json).HasParseError());
    nc::config::Value v;
    v.CopyFrom(doc, nc::config::g_CrtAllocator);
    return v;
}

struct Fixture {
    ConfigImpl config{g_EmptyNetworkConfigJSON, std::make_shared<NonPersistentOverwritesStorage>("")};
    nc::utility::FSEventsFileUpdateImpl fsevents;
    nc::utility::NativeFSManagerImpl fs_man;
    ConfigBackedNetworkConnectionsManager conn_mgr{config, fs_man};
    PanelDataPersistency persistency{conn_mgr};
    std::shared_ptr<nc::vfs::NativeHost> native_host = std::make_shared<nc::vfs::NativeHost>(fs_man, fsevents);
};

} // namespace

TEST_CASE(PREFIX "encodes native location with trailing slash and round-trips through JSON")
{
    Fixture f;
    const auto loc = f.persistency.EncodeLocation(*f.native_host, "/tmp/demo");
    REQUIRE(loc.has_value());
    CHECK(loc->is_native());
    CHECK_FALSE(loc->is_network());
    CHECK(loc->path == "/tmp/demo/");

    const auto json = f.persistency.LocationToJSON(*loc);
    REQUIRE(json.IsObject());
    CHECK(f.persistency.GetPathFromState(json) == "/tmp/demo/");

    const auto decoded = f.persistency.JSONToLocation(json);
    REQUIRE(decoded.has_value());
    CHECK(decoded->is_native());
    CHECK(decoded->path == "/tmp/demo/");
    CHECK(f.persistency.MakeFootprintString(*decoded) == f.persistency.MakeFootprintString(*loc));
    CHECK(f.persistency.MakeFootprintStringHash(*decoded) == f.persistency.MakeFootprintStringHash(*loc));
    CHECK(f.persistency.MakeVerbosePathString(*decoded) == "/tmp/demo/");
}

TEST_CASE(PREFIX "round-trips nested archive and xattr locations through JSON")
{
    Fixture f;
    const auto archive_json = ParseJSON(R"({
        "hosts_v1": [
            { "type": "native" },
            { "type": "arc_libarchive", "junction": "/tmp/foo.zip" }
        ],
        "path": "/inner/dir/"
    })");

    const auto loc = f.persistency.JSONToLocation(archive_json);
    REQUIRE(loc.has_value());
    CHECK_FALSE(loc->is_native());
    CHECK_FALSE(loc->is_network());
    CHECK(loc->hosts.size() == 2);
    CHECK(loc->path == "/inner/dir/");

    const auto reencoded = f.persistency.LocationToJSON(*loc);
    const auto decoded2 = f.persistency.JSONToLocation(reencoded);
    REQUIRE(decoded2.has_value());
    CHECK(f.persistency.MakeFootprintString(*decoded2) == f.persistency.MakeFootprintString(*loc));
    CHECK(f.persistency.MakeVerbosePathString(*decoded2) == "/tmp/foo.zip/inner/dir/");

    const auto xattr_json = ParseJSON(R"({
        "hosts_v1": [
            { "type": "native" },
            { "type": "xattr", "junction": "/tmp/file.txt" }
        ],
        "path": "/"
    })");
    const auto xattr_loc = f.persistency.JSONToLocation(xattr_json);
    REQUIRE(xattr_loc.has_value());
    CHECK(xattr_loc->hosts.size() == 2);
    CHECK(f.persistency.MakeFootprintString(*xattr_loc) != f.persistency.MakeFootprintString(*loc));
}

TEST_CASE(PREFIX "round-trips network location and resolves its connection")
{
    Fixture f;
    NetworkConnectionsManager::SFTP sftp;
    sftp.uuid = NetworkConnectionsManager::MakeUUID();
    sftp.title = "Prod";
    sftp.user = "alice";
    sftp.host = "prod.example.com";
    sftp.keypath = "";
    sftp.port = 22;
    const NetworkConnectionsManager::Connection conn{sftp};
    f.conn_mgr.InsertConnection(conn);

    const std::string raw =
        std::string{R"({"hosts_v1":[{"type":"network","uuid":")"} + sftp.uuid.ToString() + R"("}],"path":"/var/log/"})";
    const auto loc = f.persistency.JSONToLocation(ParseJSON(raw.c_str()));
    REQUIRE(loc.has_value());
    CHECK_FALSE(loc->is_native());
    CHECK(loc->is_network());

    const auto extracted = f.persistency.ExtractConnectionFromLocation(*loc);
    REQUIRE(extracted.has_value());
    CHECK(*extracted == conn);

    const std::string verbose = f.persistency.MakeVerbosePathString(*loc);
    CHECK(verbose.find("prod.example.com") != std::string::npos);
    CHECK(verbose.ends_with("/var/log/"));
}

TEST_CASE(PREFIX "rejects malformed JSON locations and handles missing state gracefully")
{
    Fixture f;
    CHECK_FALSE(f.persistency.JSONToLocation(ParseJSON("42")).has_value());
    CHECK_FALSE(f.persistency.JSONToLocation(ParseJSON("{}")).has_value());
    // Missing "type" field in host object is invalid.
    CHECK_FALSE(f.persistency.JSONToLocation(ParseJSON(R"({"hosts_v1":[{}],"path":"/"})")).has_value());
    // Archive without a parent host is invalid.
    CHECK_FALSE(
        f.persistency
            .JSONToLocation(ParseJSON(R"({"hosts_v1":[{"type":"arc_libarchive","junction":"/a.zip"}],"path":"/"})"))
            .has_value());
    // Network with invalid UUID is invalid.
    CHECK_FALSE(
        f.persistency.JSONToLocation(ParseJSON(R"({"hosts_v1":[{"type":"network","uuid":"not-a-uuid"}],"path":"/"})"))
            .has_value());

    CHECK(f.persistency.GetPathFromState(ParseJSON("{}")).empty());
    CHECK(f.persistency.GetPathFromState(ParseJSON("null")).empty());
}

TEST_CASE(PREFIX "encodes PSFS host info")
{
    Fixture f;
    const auto ps_host = nc::vfs::PSHost::GetSharedOrNew();
    const auto loc = f.persistency.EncodeLocation(*ps_host, "/");
    REQUIRE(loc.has_value());
    CHECK_FALSE(loc->is_native());
    const auto json = f.persistency.LocationToJSON(*loc);
    const auto decoded = f.persistency.JSONToLocation(json);
    REQUIRE(decoded.has_value());
    CHECK(f.persistency.MakeFootprintString(*decoded) == f.persistency.MakeFootprintString(*loc));
}
