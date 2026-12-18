// Copyright (C) 2024-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "Highlighting/LexerSettings.h"

#define PREFIX "hl::LexerSettings "

namespace HLLexerSettingsTest {

using namespace nc::viewer::hl;
using nc::viewer::hl::Style;

TEST_CASE(PREFIX "Load from a Tree-sitter JSON config")
{
    const std::string json = R"({
        "grammar": "cpp",
        "mapping": {
            "comment": "comment",
            "function.call": "function",
            "diff.plus": "diff_add"
        }
    })";

    const auto sets = ParseLexerSettings(json);
    REQUIRE(sets.has_value());
    CHECK(sets->name == "cpp");
    CHECK(!sets->query.has_value());
    CHECK(sets->capture_overrides.size() == 3);
    CHECK(sets->capture_overrides.at("function.call") == Style::Function);
    CHECK(sets->capture_overrides.at("diff.plus") == Style::DiffAdd);
}

TEST_CASE(PREFIX "Accepts legacy lexer key and rejects invalid styles or malformed JSON")
{
    const auto legacy = ParseLexerSettings(R"({"lexer": "rust"})");
    REQUIRE(legacy.has_value());
    CHECK(legacy->name == "rust");

    CHECK(!ParseLexerSettings("not json").has_value());
    CHECK(!ParseLexerSettings(R"({})").has_value());
    CHECK(!ParseLexerSettings(R"({"grammar": "cpp", "mapping": {"comment": "bogus"}})").has_value());
}

} // namespace HLLexerSettingsTest

#undef PREFIX
