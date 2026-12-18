// Copyright (C) 2018-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"

#include "ConfigImpl.h"
#include "NonPersistentOverwritesStorage.h"

using nc::config::ConfigImpl;
using nc::config::NonPersistentOverwritesStorage;
using nc::config::Token;

static std::shared_ptr<NonPersistentOverwritesStorage> MakeDummyStorage();
static std::shared_ptr<NonPersistentOverwritesStorage> MakeDummyStorage(std::string_view _value);

TEST_CASE("Config Json Value parses comments, compares numbers across signedness, and round-trips")
{
    using namespace nc::config;
    const auto parsed = ParseJSON(R"({
        // line comment
        "pos": 42,
        /* block comment */
        "neg": -7,
        "big": 18446744073709551615,
        "flt": 3.5,
        "flag": true,
        "arr": [1, "two", null,],
    })",
                                  true);
    REQUIRE(parsed);
    const Value &root = *parsed.value;
    REQUIRE(root.IsObject());
    CHECK(root["pos"].IsInt());
    CHECK(root["pos"].IsUint());
    CHECK(root["pos"].GetInt() == 42);
    CHECK(root["pos"] == Value(42));
    CHECK(root["pos"] == Value(42U));
    CHECK(root["neg"].IsInt());
    CHECK_FALSE(root["neg"].IsUint());
    CHECK(root["neg"].GetInt() == -7);
    CHECK(root["big"].IsUint64());
    CHECK_FALSE(root["big"].IsInt64());
    CHECK(root["big"].GetUint64() == std::numeric_limits<uint64_t>::max());
    CHECK(root["flt"].IsDouble());
    CHECK(root["flt"].GetDouble() == 3.5);
    CHECK(root["flag"].IsTrue());
    CHECK(root["arr"].IsArray());
    CHECK(root["arr"].Size() == 3);
    CHECK(root["arr"][1] == "two");
    CHECK(root["arr"][2].IsNull());

    // Order-independent object equality
    Value reordered{kObjectType};
    reordered.AddMember("b", Value(2));
    reordered.AddMember("a", Value(1));
    Value ordered{kObjectType};
    ordered.AddMember("a", Value(1));
    ordered.AddMember("b", Value(2));
    CHECK(ordered == reordered);

    // Round-trip serialization
    const std::string serialized = SerializeJSON(root, true);
    const auto reparsed = ParseJSON(serialized, false);
    REQUIRE(reparsed);
    CHECK(*reparsed.value == root);

    // Invalid JSON reports error
    const auto bad = ParseJSON("{\"a\": ", true);
    CHECK_FALSE(bad);
    CHECK_FALSE(bad.error.empty());
}

TEST_CASE("Config accepts an empty defaults document")
{
    const ConfigImpl config{"", MakeDummyStorage()};
}

TEST_CASE("Config accepts a valid defaults document")
{
    auto json = "{\"abra\":42}";
    const ConfigImpl config{json, MakeDummyStorage()};
}

TEST_CASE("Config throws on ivalid defaults document")
{
    auto json = "{\"abra\":42";
    try {
        const ConfigImpl config{json, MakeDummyStorage()};
        CHECK(false);
    } catch( ... ) {
        CHECK(true);
    }
}

TEST_CASE("Config finds root-level objects")
{
    auto json = "{\"abra\":42}";
    const ConfigImpl config{json, MakeDummyStorage()};

    CHECK(config.Has("abra") == true);
    CHECK(config.Has("abr") == false);
    CHECK(config.Has("abraa") == false);
    CHECK(config.Has("bra") == false);
    CHECK(config.Has("") == false);
    CHECK(config.Has("iohwfoiywgfouygsof") == false);
    CHECK(config.Has(".abra") == false);
    CHECK(config.Has("....abra") == false);
    CHECK(config.Has("abra.") == false);
    CHECK(config.Has("abra....") == false);
    CHECK(config.Has(".") == false);
    CHECK(config.Has(".......") == false);
}

TEST_CASE("Config finds nested objects")
{
    auto json = R"({"abra": {"cadabra": {"alakazam": 42} } })";
    const ConfigImpl config{json, MakeDummyStorage()};

    CHECK(config.Has("abra") == true);
    CHECK(config.Has("abra.cadabra") == true);
    CHECK(config.Has("abra.cadabra.alakazam") == true);
    CHECK(config.Has("cadabra.alakazam") == false);
    CHECK(config.Has("alakazam") == false);
}

TEST_CASE("Config.Get returns a valid value or kNullType")
{
    auto json = R"({"abra": {"cadabra": {"alakazam": 42} } })";
    const ConfigImpl config{json, MakeDummyStorage()};

    CHECK(config.Get("abra").GetType() == nc::config::Type::Object);
    CHECK(config.Get("abra.cadabra").GetType() == nc::config::Type::Object);
    CHECK(config.Get("abra.cadabra.alakazam").GetType() == nc::config::Type::Number);
    CHECK(config.Get("abra.cadabra.alakazamiwhef").GetType() == nc::config::Type::Null);
    CHECK(config.Get("").GetType() == nc::config::Type::Null);
    CHECK(config.Get("oisjhcvpowhp").GetType() == nc::config::Type::Null);
    CHECK(config.Get("!@#$$#^*^&(*&(^$%").GetType() == nc::config::Type::Null);
    CHECK(config.Get("......").GetType() == nc::config::Type::Null);
}

TEST_CASE("Config returns a valid boolean value or false")
{
    auto json = R"({"abra": true, "cadabra": false, "alakazam": 42})";
    const ConfigImpl config{json, MakeDummyStorage()};

    CHECK(config.GetBool("abra") == true);
    CHECK(config.GetBool("cadabra") == false);
    CHECK(config.GetBool("alakazam") == false);
    CHECK(config.GetBool("foobar") == false);
}

TEST_CASE("Config returns a valid int value or 0")
{
    auto json = R"({"abra": 17, "cadabra": -79.5, "alakazam": false})";
    const ConfigImpl config{json, MakeDummyStorage()};

    CHECK(config.GetInt("abra") == 17);
    CHECK(config.GetInt("cadabra") == -79);
    CHECK(config.GetInt("alakazam") == 0);
    CHECK(config.GetInt("foobar") == 0);
}

TEST_CASE("Config returns a valid string value or an empty string")
{
    auto json = R"({"abra": "abc", "cadabra": "", "alakazam": 42})";
    const ConfigImpl config{json, MakeDummyStorage()};

    CHECK(config.GetString("abra") == "abc");
    CHECK(config.GetString("cadabra").empty());
    CHECK(config.GetString("alakazam").empty());
    CHECK(config.GetString("foobar").empty());
}

TEST_CASE("Config loads a user document that still names removed keys")
{
    // The shipped defaults no longer describe the retired lazy date/size modes, but a user's
    // Config.json may still carry them. Loading must succeed and the values that still exist must
    // come from the user's document.
    const auto defaults = R"({"filePanel": {"general": {"showDotDotEntry": true}}})";
    const auto overwrites =
        R"({"filePanel": {"general": {"lazyDates": true, "lazySizes": true, "showDotDotEntry": false}}})";
    const ConfigImpl config{defaults, MakeDummyStorage(overwrites)};

    CHECK(config.GetBool("filePanel.general.showDotDotEntry") == false);
    CHECK(config.GetBool("filePanel.general.showDotDotEntry2") == false); // unknown -> default
}

TEST_CASE("Config overwrites existing values with proper types and values")
{
    auto json = "{\"abra\": 42}";
    ConfigImpl config{json, MakeDummyStorage()};

    config.Set("abra", 17);
    CHECK(config.GetInt("abra") == 17);

    config.Set("abra", "cadabra");
    CHECK(config.GetString("abra") == "cadabra");

    config.Set("abra", true);
    CHECK(config.GetBool("abra") == true);

    config.Set("abra", false);
    CHECK(config.GetBool("abra") == false);
}

TEST_CASE("Config can overwrite nested values")
{
    auto json = R"({"abra": {"cadabra": {"alakazam": 42} } })";
    ConfigImpl config{json, MakeDummyStorage()};

    config.Set("abra.cadabra.alakazam", 17);
    CHECK(config.GetInt("abra.cadabra.alakazam") == 17);
}

TEST_CASE("Config can add new values")
{
    auto json = R"({"abra": {"cadabra": {"alakazam": 42} } })";
    ConfigImpl config{json, MakeDummyStorage()};

    config.Set("abra.cadabra.alakazam2", 17);
    CHECK(config.GetInt("abra.cadabra.alakazam") == 42);
    CHECK(config.GetInt("abra.cadabra.alakazam2") == 17);
}

TEST_CASE("Config ignores setting values with no valid root node")
{
    auto json = R"({"abra": {"cadabra": {"alakazam": 42} } })";
    ConfigImpl config{json, MakeDummyStorage()};

    config.Set("abra.cadabr.alakazam", 17);
    config.Set("....cadabr.alakazam", 17);
    config.Set("abra.cadabra.alakazam....", 17);
    config.Set("abra.cadabra..alakazam", 17);
    config.Set("abra..cadabra.alakazam", 17);
    config.Set("", 17);
    CHECK(config.GetInt("abra.cadabra.alakazam") == 42);
}

TEST_CASE("Config does notify when value changed")
{
    auto json = R"({"abra": {"cadabra": {"alakazam": 42} } })";
    ConfigImpl config{json, MakeDummyStorage()};

    int num_called = 0;
    config.ObserveForever("abra.cadabra.alakazam", [&] { num_called++; });
    config.Set("abra.cadabra.alakazam", 17);
    CHECK(num_called == 1);
}

TEST_CASE("Config notifies all observers when value changed")
{
    auto json = R"({"abra": {"cadabra": {"alakazam": 42} } })";
    ConfigImpl config{json, MakeDummyStorage()};

    int num_called1 = 0;
    int num_called2 = 0;
    config.ObserveForever("abra.cadabra.alakazam", [&] { num_called1++; });
    config.ObserveForever("abra.cadabra.alakazam", [&] { num_called2++; });
    config.Set("abra.cadabra.alakazam", 17);
    CHECK(num_called1 == 1);
    CHECK(num_called2 == 1);
}

TEST_CASE("Config does notify when value was set to the same value")
{
    auto json = R"({"abra": {"cadabra": {"alakazam": 42} } })";
    ConfigImpl config{json, MakeDummyStorage()};

    int num_called = 0;
    config.ObserveForever("abra.cadabra.alakazam", [&] { num_called++; });
    config.Set("abra.cadabra.alakazam", 17);
    config.Set("abra.cadabra.alakazam", 17);
    CHECK(num_called == 1);
}

TEST_CASE("Config does stop notifying when observation token dies")
{
    auto json = R"({"abra": {"cadabra": {"alakazam": 42} } })";
    ConfigImpl config{json, MakeDummyStorage()};

    int num_called = 0;
    {
        const auto token = config.Observe("abra.cadabra.alakazam", [&] { num_called++; });
        config.Set("abra.cadabra.alakazam", 17);
    }
    config.Set("abra.cadabra.alakazam", 18);
    CHECK(num_called == 1);
}

TEST_CASE("Config can remove an obsever from its own execution")
{
    auto json = "{\"abra\": 42}";
    ConfigImpl config{json, MakeDummyStorage()};
    Token *token = new Token(config.Observe("abra", [&] { delete token; }));
    config.Set("abra", 17);
}

TEST_CASE("Config returns overwritten values")
{
    auto json1 = "{\"abra\": 42}";
    auto json2 = "{\"abra\": 80}";
    const ConfigImpl config{json1, MakeDummyStorage(json2)};
    CHECK(config.GetInt("abra") == 80);
}

TEST_CASE("Config can returns default values when an overwrite exists")
{
    auto json1 = "{\"abra\": 42}";
    auto json2 = "{\"abra\": 80}";
    const ConfigImpl config{json1, MakeDummyStorage(json2)};
    REQUIRE(config.GetDefault("abra").GetType() == nc::config::Type::Number);
    CHECK(config.GetDefault("abra").GetInt() == 42);
}

TEST_CASE("Config returns overwritten nested values")
{
    auto json1 = R"({"abra": {"cadabra": {"alakazam": 42} } })";
    auto json2 = R"({"abra": {"cadabra": {"alakazam": 17} } })";
    const ConfigImpl config{json1, MakeDummyStorage(json2)};
    CHECK(config.GetInt("abra.cadabra.alakazam") == 17);
}

TEST_CASE("Config overwrites can add a new entry")
{
    auto json1 = "{\"abra\": 42}";
    auto json2 = "{\"abra1\": 80}";
    const ConfigImpl config{json1, MakeDummyStorage(json2)};
    CHECK(config.GetInt("abra") == 42);
    CHECK(config.GetInt("abra1") == 80);
}

TEST_CASE("Config overwrites can add a new nested entry")
{
    auto json1 = "{\"abra\": 42}";
    auto json2 = R"({"abra1": {"cadabra": {"alakazam": 90} } })";
    const ConfigImpl config{json1, MakeDummyStorage(json2)};
    CHECK(config.GetInt("abra1.cadabra.alakazam") == 90);
}

TEST_CASE("Config overwrites can change an entry type")
{
    auto json1 = "{\"abra\": 42}";
    auto json2 = R"({"abra": "ttt"})";
    const ConfigImpl config{json1, MakeDummyStorage(json2)};
    CHECK(config.GetString("abra") == "ttt");
}

TEST_CASE("Config overwrites can change an entry type even to object type")
{
    auto json1 = "{\"abra\": 42}";
    auto json2 = R"({"abra": {"cadabra": {"alakazam": 90} } })";
    const ConfigImpl config{json1, MakeDummyStorage(json2)};
    CHECK(config.GetInt("abra.cadabra.alakazam") == 90);
}

TEST_CASE("Config ignores broken overwrites data")
{
    auto json1 = "{\"abra\": 42}";
    auto json2 = "sodfbjosbfljsegfogw!@@#%$**&(";
    const ConfigImpl config{json1, MakeDummyStorage(json2)};
    CHECK(config.GetInt("abra") == 42);
}

TEST_CASE("Config saves overwrites")
{
    auto json = R"({"abra": {"cadabra": {"alakazam": 42} } })";
    const auto storage = std::make_shared<NonPersistentOverwritesStorage>("");

    {
        ConfigImpl config{json, storage};
        config.Set("abra.cadabra.alakazam", 17);
    }
    {
        const ConfigImpl config{json, storage};
        CHECK(config.GetInt("abra.cadabra.alakazam") == 17);
    }
}

TEST_CASE("Config saves overwritten entries which are absent in defaults")
{
    auto json1 = R"({"abra": {"cadabra": {"alakazam": 42} } })";
    auto json2 = R"({"abra2": {"cadabra": {"alakazam": 50} } })";
    const auto storage = std::make_shared<NonPersistentOverwritesStorage>(json2);

    {
        ConfigImpl config{json1, storage};
        config.Set("abra2.cadabra.alakazam", 17);
    }
    {
        const ConfigImpl config{json1, storage};
        CHECK(config.GetInt("abra2.cadabra.alakazam") == 17);
    }
}

TEST_CASE("Config can revert to default values")
{
    auto json1 = R"({"abra": {"cadabra": {"alakazam": 42} } })";
    auto json2 = R"({"abra": {"cadabra": {"alakazam": 17} } })";
    ConfigImpl config{json1, MakeDummyStorage(json2)};
    CHECK(config.GetInt("abra.cadabra.alakazam") == 17);
    config.ResetToDefaults();
    CHECK(config.GetInt("abra.cadabra.alakazam") == 42);
}

TEST_CASE("Config calls observers when reverting to default values")
{
    auto json1 = R"({"abra": {"cadabra": {"alakazam": 42} } })";
    auto json2 = R"({"abra": {"cadabra": {"alakazam": 17} } })";
    ConfigImpl config{json1, MakeDummyStorage(json2)};
    int num_called = 0;
    config.ObserveForever("abra.cadabra.alakazam", [&] { num_called++; });
    config.ResetToDefaults();
    CHECK(num_called == 1);
}

TEST_CASE("Config calls observers for absent entries when reverting to default values")
{
    auto json1 = "{}";
    auto json2 = R"({"abra": {"cadabra": {"alakazam": 17} } })";
    ConfigImpl config{json1, MakeDummyStorage(json2)};
    int num_called = 0;
    config.ObserveForever("abra.cadabra.alakazam", [&] { num_called++; });
    config.ResetToDefaults();
    CHECK(num_called == 1);
}

TEST_CASE("Config calls observers for added entries when reverting to default values")
{
    auto json1 = R"({"abra": {"cadabra": {"alakazam": 17} } })";
    auto json2 = "{\"abra\": 42}";
    ConfigImpl config{json1, MakeDummyStorage(json2)};
    int num_called = 0;
    config.ObserveForever("abra", [&] { num_called++; });
    config.ObserveForever("abra.cadabra", [&] { num_called++; });
    config.ObserveForever("abra.cadabra.alakazam", [&] { num_called++; });
    config.ResetToDefaults();
    CHECK(num_called == 3);
}

TEST_CASE("Config reloads externally changed overwrites")
{
    auto json1 = R"({"abra": {"cadabra": {"alakazam": 42} } })";
    auto json2 = R"({"abra": {"cadabra": {"alakazam": 17} } })";
    const auto storage = std::make_shared<NonPersistentOverwritesStorage>(json2);
    ConfigImpl config{json1, storage};
    int num_called = 0;
    config.ObserveForever("abra.cadabra.alakazam", [&] { num_called++; });
    auto json3 = R"({"abra": {"cadabra": {"alakazam": 55} } })";
    storage->ExternalWrite(json3);
    CHECK(num_called == 1);
    CHECK(config.GetInt("abra.cadabra.alakazam") == 55);
}

static std::shared_ptr<NonPersistentOverwritesStorage> MakeDummyStorage()
{
    return MakeDummyStorage("");
}

static std::shared_ptr<NonPersistentOverwritesStorage> MakeDummyStorage(std::string_view _value)
{
    return std::make_shared<NonPersistentOverwritesStorage>(_value);
}
