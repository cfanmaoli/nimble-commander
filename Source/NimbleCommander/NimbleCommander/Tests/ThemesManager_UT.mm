// Copyright (C) 2022-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <NimbleCommander/Core/Theming/ThemePersistence.h>
#include <NimbleCommander/Core/Theming/ThemesManager.h>
#include <NimbleCommander/Core/Theming/Theme.h>
#include <Config/ConfigImpl.h>
#include <Config/NonPersistentOverwritesStorage.h>
#include <Config/Json.h>

#include <NimbleCommander/Core/Theming/SystemThemeDetector.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <memory>
#include <set>
#include <thread>

using nc::ThemeAppearance;
using nc::ThemesManager;
using nc::config::ConfigImpl;
using nc::config::NonPersistentOverwritesStorage;

#define PREFIX "ThemesManager "

static std::shared_ptr<NonPersistentOverwritesStorage> MakeDummyStorage()
{
    return std::make_shared<NonPersistentOverwritesStorage>("");
}

static std::string ReplQuotes(std::string_view src)
{
    std::string s(src);
    std::ranges::replace(s, '\'', '\"');
    return s;
}

static std::shared_ptr<NonPersistentOverwritesStorage> MakeOverwritesStorage(std::string_view _src)
{
    return std::make_shared<NonPersistentOverwritesStorage>(ReplQuotes(_src));
}

static nc::config::Value JSONToObj(std::string_view _json)
{
    if( _json.empty() )
        return nc::config::Value(nc::config::kNullType);

    auto parsed = nc::config::ParseJSON(_json, true);
    if( !parsed ) {
        throw std::invalid_argument{parsed.error};
    }
    return std::move(*parsed.value);
}

TEST_CASE(PREFIX "Constructs from config")
{
    const auto json = "\
    {\
        'current': 'first',\
        'themes': {\
            'themes_v1': [\
                {'themeName': 'first'},\
                {'themeName': 'second'}\
            ]\
        }\
    }\
    ";
    ConfigImpl config{ReplQuotes(json), MakeDummyStorage()};
    const ThemesManager man(config, "current", "themes");

    // Now query some of the read-only API entrypoints to verify this dummy state
    CHECK(man.SelectedThemeName() == "first");
    CHECK_NOTHROW(man.SelectedTheme()); // currently themes don't provide their names
    CHECK(man.ThemeNames() == std::vector<std::string>{"first", "second"});
    CHECK(man.HasDefaultSettings("first"));
    CHECK(man.HasDefaultSettings("second"));
    CHECK(!man.CanBeRemoved("first"));
    CHECK(!man.CanBeRemoved("second"));
}

TEST_CASE(PREFIX "Switches between light/dark themes when selected manually")
{
    const auto json = "\
    {\
        'current': 'first',\
        'themes': {\
            'themes_v1': [\
                {'themeName': 'first', 'themeAppearance': 'light'},\
                {'themeName': 'second', 'themeAppearance': 'dark'}\
            ]\
        }\
    }\
    ";
    ConfigImpl config{ReplQuotes(json), MakeDummyStorage()};
    ThemesManager man(config, "current", "themes");

    // Now query some of the read-only API entrypoints to verify this dummy state
    // "first" is now selected
    CHECK(man.SelectedTheme()->AppearanceType() == ThemeAppearance::Light);

    man.SelectTheme("second");
    CHECK(man.SelectedTheme()->AppearanceType() == ThemeAppearance::Dark);

    man.SelectTheme("first");
    CHECK(man.SelectedTheme()->AppearanceType() == ThemeAppearance::Light);
}

TEST_CASE(PREFIX "Switches between light/dark themes when system theme changes")
{
    const auto json = "\
    {\
        'current': 'first',\
        'themes': {\
            'automaticSwitching': {\
                'enabled': true,\
                'light': 'first',\
                'dark': 'second'\
            },\
            'themes_v1': [\
                {'themeName': 'first', 'themeAppearance': 'light'},\
                {'themeName': 'second', 'themeAppearance': 'dark'}\
            ]\
        }\
    }\
    ";
    ConfigImpl config{ReplQuotes(json), MakeDummyStorage()};

    SECTION("Enabled")
    {
        ThemesManager man(config, "current", "themes");

        // Expect no changes
        man.NotifyAboutSystemAppearanceChange(ThemeAppearance::Light);
        CHECK(man.SelectedThemeName() == "first");

        // Now should switch to second
        man.NotifyAboutSystemAppearanceChange(ThemeAppearance::Dark);
        CHECK(man.SelectedThemeName() == "second");

        // Nothing to change
        man.NotifyAboutSystemAppearanceChange(ThemeAppearance::Dark);
        CHECK(man.SelectedThemeName() == "second");

        // And first again
        man.NotifyAboutSystemAppearanceChange(ThemeAppearance::Light);
        CHECK(man.SelectedThemeName() == "first");

        // Nothing to change
        man.NotifyAboutSystemAppearanceChange(ThemeAppearance::Light);
        CHECK(man.SelectedThemeName() == "first");
    }
    SECTION("Disabled")
    {
        config.Set("themes.automaticSwitching.enabled", false);
        ThemesManager man(config, "current", "themes");
        // Nope
        man.NotifyAboutSystemAppearanceChange(ThemeAppearance::Light);
        CHECK(man.SelectedThemeName() == "first");
        // Nope
        man.NotifyAboutSystemAppearanceChange(ThemeAppearance::Dark);
        CHECK(man.SelectedThemeName() == "first");
        // Again nope
        man.NotifyAboutSystemAppearanceChange(ThemeAppearance::Light);
        CHECK(man.SelectedThemeName() == "first");
    }
    SECTION("Enabled, garbage data")
    {
        config.Set("themes.automaticSwitching.light", "IDontExist");
        config.Set("themes.automaticSwitching.dark", "MeNeither");
        ThemesManager man(config, "current", "themes");
        // Gracefully ignores bogus settings
        man.NotifyAboutSystemAppearanceChange(ThemeAppearance::Light);
        CHECK(man.SelectedThemeName() == "first");
        // Gracefully ignores bogus settings
        man.NotifyAboutSystemAppearanceChange(ThemeAppearance::Dark);
        CHECK(man.SelectedThemeName() == "first");
    }
}

TEST_CASE(PREFIX "API for themes switching")
{
    const auto json = "\
    {\
        'current': 'first',\
        'themes': {\
            'automaticSwitching': {\
                'enabled': true,\
                'light': 'first',\
                'dark': 'second'\
            },\
            'themes_v1': [\
                {'themeName': 'first', 'themeAppearance': 'light'},\
                {'themeName': 'second', 'themeAppearance': 'dark'}\
            ]\
        }\
    }\
    ";
    ConfigImpl config{ReplQuotes(json), MakeDummyStorage()};
    SECTION("AutomaticSwitching()")
    {
        SECTION("Original")
        {
            const ThemesManager man(config, "current", "themes");
            auto as = man.AutomaticSwitching();
            CHECK(as.enabled == true);
            CHECK(as.light == "first");
            CHECK(as.dark == "second");
        }
        SECTION("Disabled")
        {
            config.Set("themes.automaticSwitching.enabled", false);
            const ThemesManager man(config, "current", "themes");
            auto as = man.AutomaticSwitching();
            CHECK(as.enabled == false);
            CHECK(as.light == "first");
            CHECK(as.dark == "second");
        }
        SECTION("Light")
        {
            config.Set("themes.automaticSwitching.light", "Foo");
            const ThemesManager man(config, "current", "themes");
            auto as = man.AutomaticSwitching();
            CHECK(as.enabled == true);
            CHECK(as.light == "Foo");
            CHECK(as.dark == "second");
        }
        SECTION("Dark")
        {
            config.Set("themes.automaticSwitching.dark", "Bar");
            const ThemesManager man(config, "current", "themes");
            auto as = man.AutomaticSwitching();
            CHECK(as.enabled == true);
            CHECK(as.light == "first");
            CHECK(as.dark == "Bar");
        }
    }
    SECTION("SetAutomaticSwitching()")
    {
        ThemesManager man(config, "current", "themes");
        auto as = man.AutomaticSwitching();
        SECTION("enabled")
        {
            as.enabled = false;
            man.SetAutomaticSwitching(as);
            CHECK(man.AutomaticSwitching().enabled == false);
            CHECK(config.GetBool("themes.automaticSwitching.enabled") == false);
        }
        SECTION("light")
        {
            as.light = "Foo";
            man.SetAutomaticSwitching(as);
            CHECK(man.AutomaticSwitching().light == "Foo");
            CHECK(config.GetString("themes.automaticSwitching.light") == "Foo");
        }
        SECTION("dark")
        {
            as.dark = "Bar";
            man.SetAutomaticSwitching(as);
            CHECK(man.AutomaticSwitching().dark == "Bar");
            CHECK(config.GetString("themes.automaticSwitching.dark") == "Bar");
        }
    }
}

TEST_CASE(PREFIX "Updates automatic theme if a referenced was deleted")
{
    const auto defaults = "\
    {\
        'current': 'Light',\
        'themes': {\
            'automaticSwitching': {\
                'enabled': true,\
                'light': 'third',\
                'dark': 'fourth'\
            },\
            'themes_v1': [\
                {'themeName': 'Light', 'themeAppearance': 'light'},\
                {'themeName': 'Dark', 'themeAppearance': 'dark'}\
            ]\
        }\
    }";
    const auto themes = "\[\
                {'themeName': 'Light', 'themeAppearance': 'light'},\
                {'themeName': 'Dark', 'themeAppearance': 'dark'},\
                {'themeName': 'third', 'themeAppearance': 'light'},\
                {'themeName': 'fourth', 'themeAppearance': 'dark'}]";
    ConfigImpl config{ReplQuotes(defaults), MakeDummyStorage()};
    config.Set("themes.themes_v1", JSONToObj(ReplQuotes(themes)));
    ThemesManager man(config, "current", "themes");
    SECTION("Removed a light theme")
    {
        man.RemoveTheme("third");
        CHECK(man.AutomaticSwitching().enabled == true);
        CHECK(man.AutomaticSwitching().light == "Light");
        CHECK(man.AutomaticSwitching().dark == "fourth");
    }
    SECTION("Removed a dark theme")
    {
        man.RemoveTheme("fourth");
        CHECK(man.AutomaticSwitching().enabled == true);
        CHECK(man.AutomaticSwitching().light == "third");
        CHECK(man.AutomaticSwitching().dark == "Dark");
    }
}

TEST_CASE(PREFIX "Picking a new name for a duplicate theme")
{
    const auto json = "\
    {\
        'current': 'name',\
        'themes': {\
            'themes_v1': [\
                {'themeName': 'name'},\
                {'themeName': 'name 2'},\
                {'themeName': 'another'}\
            ]\
        }\
    }\
    ";
    ConfigImpl config{ReplQuotes(json), MakeDummyStorage()};
    const ThemesManager man(config, "current", "themes");

    CHECK(man.SuitableNameForNewTheme("name") == "name 3");
    CHECK(man.SuitableNameForNewTheme("name ") == "name ");
    CHECK(man.SuitableNameForNewTheme("name 2") == "name 3");
    CHECK(man.SuitableNameForNewTheme("name 2 ") == "name 2 ");
    CHECK(man.SuitableNameForNewTheme("another") == "another 2");
    CHECK(man.SuitableNameForNewTheme("not here") == "not here");
    CHECK(man.SuitableNameForNewTheme("name2") == "name2");
    CHECK(man.SuitableNameForNewTheme("1") == "1");
    CHECK(man.SuitableNameForNewTheme(" 1") == " 1");
    CHECK(man.SuitableNameForNewTheme("1 ") == "1 ");
    CHECK(man.SuitableNameForNewTheme("").empty());
    CHECK(man.SuitableNameForNewTheme(" ") == " ");
}

TEST_CASE(PREFIX "Renames 'Modern' to 'Light'")
{
    const auto json = "\
    {\
        'current': 'Modern',\
        'themes': {\
            'themes_v1': [\
                {'themeName': 'Modern'},\
                {'themeName': 'second'}\
            ]\
        }\
    }\
    ";
    ConfigImpl config{ReplQuotes(json), MakeDummyStorage()};
    const ThemesManager man(config, "current", "themes");
    CHECK(man.ThemeNames() == std::vector<std::string>{"Light", "second"});
    CHECK(man.SelectedThemeName() == "Light");
}

TEST_CASE(PREFIX "New themes can be added when there are overwrites already")
{
    const auto defaults = "\
    {\
        'current': 'Light',\
        'themes': {\
            'themes_v1': [\
                {'themeName': 'Light', 'themeAppearance': 'light'},\
                {'themeName': 'Dark', 'themeAppearance': 'dark'},\
                {'themeName': 'Grey', 'themeAppearance': 'dark'}\
            ]\
        }\
    }";
    const auto overwrites = "\
    {\
        'current': 'Light',\
        'themes': {\
            'themes_v1': [\
                {'themeName': 'Light', 'themeAppearance': 'dark'},\
                {'themeName': 'Dark', 'themeAppearance': 'light'},\
                {'themeName': 'Blue', 'themeAppearance': 'light'}\
            ]\
        }\
    }";
    ConfigImpl config{ReplQuotes(defaults), MakeOverwritesStorage(overwrites)};
    ThemesManager man(config, "current", "themes");
    CHECK(man.ThemeNames() == std::vector<std::string>{"Light", "Dark", "Grey", "Blue"});
    CHECK(man.SelectTheme("Light"));
    CHECK(man.SelectedTheme()->AppearanceType() == ThemeAppearance::Dark);
    CHECK(man.SelectTheme("Dark"));
    CHECK(man.SelectedTheme()->AppearanceType() == ThemeAppearance::Light);
    CHECK(man.SelectTheme("Grey"));
    CHECK(man.SelectedTheme()->AppearanceType() == ThemeAppearance::Dark);
    CHECK(man.SelectTheme("Blue"));
    CHECK(man.SelectedTheme()->AppearanceType() == ThemeAppearance::Light);
}

TEST_CASE(PREFIX "DiscardAllThemesChanges reverts modified defaults while preserving custom themes")
{
    const auto defaults = "\
    {\
        'current': 'Light',\
        'themes': {\
            'themes_v1': [\
                {'themeName': 'Light', 'themeAppearance': 'light'},\
                {'themeName': 'Dark', 'themeAppearance': 'dark'}\
            ]\
        }\
    }";
    const auto overwrites = "\
    {\
        'current': 'Light',\
        'themes': {\
            'themes_v1': [\
                {'themeName': 'Light', 'themeAppearance': 'dark'},\
                {'themeName': 'Dark', 'themeAppearance': 'light'},\
                {'themeName': 'Custom', 'themeAppearance': 'dark'}\
            ]\
        }\
    }";
    ConfigImpl config{ReplQuotes(defaults), MakeOverwritesStorage(overwrites)};
    ThemesManager man(config, "current", "themes");

    CHECK(man.HasAnyModifiedDefaultTheme());
    CHECK(man.SelectedTheme()->AppearanceType() == ThemeAppearance::Dark);

    int notifications = 0;
    auto ticket = man.ObserveChanges(ThemesManager::Notifications::Appearance, [&] { ++notifications; });

    CHECK(man.DiscardAllThemesChanges());
    CHECK(!man.HasAnyModifiedDefaultTheme());
    CHECK(!man.DiscardAllThemesChanges());
    CHECK(notifications == 1);
    CHECK(man.ThemeNames() == std::vector<std::string>{"Light", "Dark", "Custom"});
    CHECK(man.SelectedTheme()->AppearanceType() == ThemeAppearance::Light);
    CHECK(man.SelectTheme("Dark"));
    CHECK(man.SelectedTheme()->AppearanceType() == ThemeAppearance::Dark);
    CHECK(man.SelectTheme("Custom"));
    CHECK(man.SelectedTheme()->AppearanceType() == ThemeAppearance::Dark);
}

namespace {

const nc::config::Document &BundledConfigDoc()
{
    [[clang::no_destroy]] static const std::unique_ptr<nc::config::Document> doc = [] {
        const std::filesystem::path path =
            std::filesystem::path(__FILE__).parent_path().parent_path() / "Resources" / "Config.json";
        std::ifstream stream(path);
        const std::string text((std::istreambuf_iterator<char>(stream)), std::istreambuf_iterator<char>());
        auto parsed = nc::config::ParseJSON(text, true);
        return std::make_unique<nc::config::Document>(parsed ? std::move(*parsed.value) : nc::config::Document{});
    }();
    return *doc;
}

const nc::config::Value *BundledThemesArray()
{
    const auto &doc = BundledConfigDoc();
    if( !doc.IsObject() )
        return nullptr;
    const auto themes_it = doc.FindMember("themes");
    if( themes_it == doc.MemberEnd() || !themes_it->value.IsObject() )
        return nullptr;
    const auto v1_it = themes_it->value.FindMember("themes_v1");
    if( v1_it == themes_it->value.MemberEnd() || !v1_it->value.IsArray() )
        return nullptr;
    return &v1_it->value;
}

double RelativeLuminance(NSColor *_color)
{
    NSColor *const c = [_color colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    REQUIRE(c != nil);
    const auto linear = [](double _v) { return _v <= 0.04045 ? _v / 12.92 : std::pow((_v + 0.055) / 1.055, 2.4); };
    return (0.2126 * linear(c.redComponent)) + (0.7152 * linear(c.greenComponent)) + (0.0722 * linear(c.blueComponent));
}

double ContrastRatio(NSColor *_fg, NSColor *_bg)
{
    NSColor *const fg = [_fg colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    NSColor *const bg = [_bg colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    REQUIRE(fg != nil);
    REQUIRE(bg != nil);
    const double a = fg.alphaComponent;
    NSColor *const blended = [NSColor colorWithSRGBRed:(fg.redComponent * a) + (bg.redComponent * (1. - a))
                                                 green:(fg.greenComponent * a) + (bg.greenComponent * (1. - a))
                                                  blue:(fg.blueComponent * a) + (bg.blueComponent * (1. - a))
                                                 alpha:1.];
    const double l1 = RelativeLuminance(blended);
    const double l2 = RelativeLuminance(bg);
    return (std::max(l1, l2) + 0.05) / (std::min(l1, l2) + 0.05);
}

std::string HeaderTextColorValue(const ThemesManager &_manager, const std::string &_theme)
{
    const auto doc = _manager.ThemeData(_theme);
    if( !doc->IsObject() )
        return {};
    const auto it = doc->FindMember("filePanelsHeaderTextColor");
    return it != doc->MemberEnd() && it->value.IsString() ? it->value.GetString() : std::string{};
}

} // namespace

TEST_CASE(PREFIX "Bundled themes keep all 18 names and valid default references")
{
    const nc::config::Value *const themes = BundledThemesArray();
    REQUIRE(themes != nullptr);
    std::vector<std::string> names;
    for( const auto &theme : themes->GetArray() )
        names.emplace_back(theme["themeName"].GetString());
    const std::set<std::string> unique(names.begin(), names.end());
    CHECK(unique.size() == names.size());
    CHECK(names.size() == 18);
    for( const char *name : {"Light",
                             "Dark",
                             "Classic",
                             "Solarized Dark",
                             "Solarized Light",
                             "Nord",
                             "Dracula",
                             "Gruvbox Dark",
                             "Gruvbox Light",
                             "One Dark",
                             "Tokyo Night",
                             "Catppuccin Mocha",
                             "Catppuccin Latte",
                             "GitHub Dark",
                             "Monokai",
                             "GitHub Light",
                             "Rosé Pine",
                             "Rosé Pine Dawn"} ) {
        INFO(name);
        CHECK(unique.contains(name));
    }
    CHECK(unique.contains(BundledConfigDoc()["general"]["theme"].GetString()));
    const auto &switching = BundledConfigDoc()["themes"]["automaticSwitching"];
    CHECK(unique.contains(switching["light"].GetString()));
    CHECK(unique.contains(switching["dark"].GetString()));
}

TEST_CASE(PREFIX "Bundled themes have complete keys, parseable colors/fonts, and readable header contrast")
{
    const nc::config::Value *const themes = BundledThemesArray();
    REQUIRE(themes != nullptr);
    const auto arr = themes->GetArray();
    REQUIRE(!arr.Empty());

    std::set<std::string> reference_keys;
    for( auto it = arr[0].MemberBegin(); it != arr[0].MemberEnd(); ++it )
        reference_keys.emplace(it->name.GetString());

    for( const auto &theme : arr ) {
        const std::string name = theme["themeName"].GetString();
        INFO(name);
        const std::string_view appearance = theme["themeAppearance"].GetString();
        CHECK((appearance == "light" || appearance == "dark"));

        std::set<std::string> keys;
        for( auto it = theme.MemberBegin(); it != theme.MemberEnd(); ++it ) {
            const char *const key = it->name.GetString();
            keys.emplace(key);
            if( !it->value.IsString() )
                continue;
            const std::string_view key_view{key};
            if( key_view.contains("Color") ) {
                INFO(key);
                CHECK(nc::ThemePersistence::ExtractColor(theme, key) != nil);
            }
            else if( key_view.ends_with("Font") ) {
                INFO(key);
                CHECK(nc::ThemePersistence::ExtractFont(theme, key) != nil);
            }
        }
        CHECK(keys == reference_keys);

        NSColor *const active_fg = nc::ThemePersistence::ExtractColor(theme, "filePanelsHeaderActiveTextColor");
        NSColor *const active_bg = nc::ThemePersistence::ExtractColor(theme, "filePanelsHeaderActiveBackgroundColor");
        REQUIRE(active_fg != nil);
        REQUIRE(active_bg != nil);
        CHECK(ContrastRatio(active_fg, active_bg) >= 4.5);

        NSColor *const inactive_fg = nc::ThemePersistence::ExtractColor(theme, "filePanelsHeaderTextColor");
        NSColor *const inactive_bg =
            nc::ThemePersistence::ExtractColor(theme, "filePanelsHeaderInactiveBackgroundColor");
        REQUIRE(inactive_fg != nil);
        REQUIRE(inactive_bg != nil);
        CHECK(ContrastRatio(inactive_fg, inactive_bg) >= 3.5);

        NSColor *const path_sep = nc::ThemePersistence::ExtractColor(theme, "filePanelsHeaderPathSeparatorColor");
        REQUIRE(path_sep != nil);
        CHECK(ContrastRatio(path_sep, active_bg) >= 3.0);
        CHECK(ContrastRatio(path_sep, inactive_bg) >= 3.0);
    }
}

TEST_CASE(PREFIX "DiscardAllThemesChanges clears override when no custom themes remain")
{
    const auto new_defaults = "\
    {\
        'current': 'Light',\
        'themes': {\
            'themes_v1': [\
                {'themeName': 'Light', 'themeAppearance': 'light', 'filePanelsHeaderTextColor': '#525866'},\
                {'themeName': 'Dark', 'themeAppearance': 'dark', 'filePanelsHeaderTextColor': '#9898A2'},\
                {'themeName': 'Rosé Pine', 'themeAppearance': 'dark', 'filePanelsHeaderTextColor': '#A39FBE'},\
                {'themeName': 'GitHub Light', 'themeAppearance': 'light', 'filePanelsHeaderTextColor': '#59636E'}\
            ]\
        }\
    }";
    const auto saved = "\
    {\
        'themes': {\
            'themes_v1': [\
                {'themeName': 'Light', 'themeAppearance': 'light', 'filePanelsHeaderTextColor': '#FF0000'},\
                {'themeName': 'Dark', 'themeAppearance': 'dark', 'filePanelsHeaderTextColor': '#9898A2'},\
                {'themeName': 'Rosé Pine', 'themeAppearance': 'dark', 'filePanelsHeaderTextColor': '#A39FBE'},\
                {'themeName': 'GitHub Light', 'themeAppearance': 'light', 'filePanelsHeaderTextColor': '#59636E'}\
            ]\
        }\
    }";
    ConfigImpl config{ReplQuotes(new_defaults), MakeOverwritesStorage(saved)};
    ThemesManager man(config, "current", "themes");
    CHECK(man.HasAnyModifiedDefaultTheme());
    REQUIRE(man.DiscardAllThemesChanges());
    CHECK(!man.HasAnyModifiedDefaultTheme());
    CHECK(HeaderTextColorValue(man, "Light") == "#525866");
    const bool same = config.Get("themes.themes_v1") == config.GetDefault("themes.themes_v1");
    CHECK(same);
}

TEST_CASE(PREFIX "Concurrent CurrentTheme and SelectedTheme snapshots stay valid across theme switches")
{
    const auto defaults = "\
    {\
        'current': 'Light',\
        'themes': {\
            'themes_v1': [\
                {'themeName': 'Light', 'themeAppearance': 'light'},\
                {'themeName': 'Dark', 'themeAppearance': 'dark'}\
            ]\
        }\
    }";
    ConfigImpl config{ReplQuotes(defaults), MakeOverwritesStorage("{}")};
    ThemesManager man(config, "current", "themes", true);

    std::atomic_bool done{false};
    std::atomic_uint64_t reads{0};
    std::atomic_bool saw_invalid{false};

    std::vector<std::thread> readers;
    readers.reserve(4);
    for( int i = 0; i < 4; ++i ) {
        readers.emplace_back([&] {
            while( !done.load(std::memory_order_relaxed) ) {
                const auto g = nc::CurrentTheme();
                const auto s = man.SelectedTheme();
                if( !g || !s || g->Generation() == 0 || s->Generation() == 0 ) {
                    saw_invalid.store(true, std::memory_order_relaxed);
                    break;
                }
                const auto ga = g->AppearanceType();
                const auto sa = s->AppearanceType();
                if( (ga != ThemeAppearance::Light && ga != ThemeAppearance::Dark) ||
                    (sa != ThemeAppearance::Light && sa != ThemeAppearance::Dark) ) {
                    saw_invalid.store(true, std::memory_order_relaxed);
                    break;
                }
                reads.fetch_add(1, std::memory_order_relaxed);
            }
        });
    }

    for( int iter = 0; iter < 60; ++iter ) {
        REQUIRE(man.SelectTheme((iter % 2) == 0 ? "Dark" : "Light"));
    }
    done.store(true, std::memory_order_relaxed);
    for( auto &t : readers )
        t.join();

    CHECK(!saw_invalid.load());
    CHECK(reads.load() > 0);
}

TEST_CASE(PREFIX "Global CurrentTheme publication is gated by publish_global flag")
{
    const auto light_cfg_json = "\
    {\
        'current': 'Light',\
        'themes': {\
            'themes_v1': [\
                {'themeName': 'Light', 'themeAppearance': 'light'},\
                {'themeName': 'Dark', 'themeAppearance': 'dark'}\
            ]\
        }\
    }";
    ConfigImpl pub_cfg{ReplQuotes(light_cfg_json), MakeDummyStorage()};
    ThemesManager publisher(pub_cfg, "current", "themes", true);
    REQUIRE(nc::CurrentTheme()->AppearanceType() == ThemeAppearance::Light);

    // A non-publishing ThemesManager (default _publish_global = false) must not clobber nc::CurrentTheme().
    const auto dark_cfg_json = "\
    {\
        'current': 'Dark',\
        'themes': {\
            'themes_v1': [\
                {'themeName': 'Light', 'themeAppearance': 'light'},\
                {'themeName': 'Dark', 'themeAppearance': 'dark'}\
            ]\
        }\
    }";
    ConfigImpl isolated_cfg{ReplQuotes(dark_cfg_json), MakeDummyStorage()};
    ThemesManager isolated(isolated_cfg, "current", "themes");
    CHECK(isolated.SelectedTheme()->AppearanceType() == ThemeAppearance::Dark);
    CHECK(nc::CurrentTheme()->AppearanceType() == ThemeAppearance::Light);

    REQUIRE(isolated.SelectTheme("Light"));
    CHECK(isolated.SelectedTheme()->AppearanceType() == ThemeAppearance::Light);
    CHECK(nc::CurrentTheme()->AppearanceType() == ThemeAppearance::Light);

    REQUIRE(publisher.SelectTheme("Dark"));
    CHECK(nc::CurrentTheme()->AppearanceType() == ThemeAppearance::Dark);
}

TEST_CASE(PREFIX "Initial system appearance selects auto-switched theme in a single Theme build")
{
    const auto json = "\
    {\
        'current': 'Light',\
        'themes': {\
            'automaticSwitching': {\
                'enabled': true,\
                'light': 'Light',\
                'dark': 'Dark'\
            },\
            'themes_v1': [\
                {'themeName': 'Light', 'themeAppearance': 'light'},\
                {'themeName': 'Dark', 'themeAppearance': 'dark'}\
            ]\
        }\
    }";
    ConfigImpl config_baseline{ReplQuotes(json), MakeDummyStorage()};
    const ThemesManager baseline(config_baseline, "current", "themes");
    const uint64_t gen_before = baseline.SelectedTheme()->Generation();

    ConfigImpl config_auto{ReplQuotes(json), MakeDummyStorage()};
    const ThemesManager man(config_auto, "current", "themes", false, ThemeAppearance::Dark);
    CHECK(man.SelectedThemeName() == "Dark");
    CHECK(man.SelectedTheme()->AppearanceType() == ThemeAppearance::Dark);
    CHECK(config_auto.GetString("current") == "Dark");
    // Only ONE Theme object was constructed despite switching from Light -> Dark at init.
    CHECK(man.SelectedTheme()->Generation() == gen_before + 1);
}
