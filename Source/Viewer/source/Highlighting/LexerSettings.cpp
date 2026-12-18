// Copyright (C) 2024-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Viewer/Highlighting/LexerSettings.h>
#include <fmt/format.h>
#include <rapidjson/document.h>
#include <rapidjson/error/en.h>

namespace nc::viewer::hl {

std::expected<LexerSettings, std::string> ParseLexerSettings(std::string_view _json) noexcept
{
    rapidjson::Document doc;
    doc.Parse<rapidjson::kParseCommentsFlag>(_json.data(), _json.size());
    if( doc.HasParseError() )
        return std::unexpected{fmt::format("Failed to parse JSON: {} at offset {}",
                                           rapidjson::GetParseError_En(doc.GetParseError()),
                                           static_cast<size_t>(doc.GetErrorOffset()))};
    if( !doc.IsObject() )
        return std::unexpected{std::string{"Failed to parse JSON: the root is not an object"}};

    // Accept "grammar" (Tree-sitter native) or legacy "lexer" key.
    auto grammar_it = doc.FindMember("grammar");
    if( grammar_it == doc.MemberEnd() )
        grammar_it = doc.FindMember("lexer");
    if( grammar_it == doc.MemberEnd() || !grammar_it->value.IsString() )
        return std::unexpected{std::string{"Failed to parse JSON: no 'grammar' string"}};

    LexerSettings sets;
    sets.name = grammar_it->value.GetString();
    if( sets.name.empty() )
        return std::unexpected{std::string{"Failed to parse JSON: 'grammar' must not be empty"}};

    if( const auto query_it = doc.FindMember("query"); query_it != doc.MemberEnd() && !query_it->value.IsNull() ) {
        if( !query_it->value.IsString() )
            return std::unexpected{std::string{"Failed to parse JSON: 'query' must be a string"}};
        sets.query = query_it->value.GetString();
    }

    if( const auto mapping_it = doc.FindMember("mapping");
        mapping_it != doc.MemberEnd() && !mapping_it->value.IsNull() ) {
        if( !mapping_it->value.IsObject() )
            return std::unexpected{std::string{"Failed to parse JSON: 'mapping' is not an object"}};
        for( auto it = mapping_it->value.MemberBegin(); it != mapping_it->value.MemberEnd(); ++it ) {
            if( !it->value.IsString() )
                return std::unexpected{std::string{"Failed to parse JSON: a mapping value is not a string"}};
            const std::string key = it->name.GetString();
            const std::string value = it->value.GetString();
            const std::optional<Style> mapped = StyleFromName(value);
            if( !mapped )
                return std::unexpected{fmt::format("Unknown style '{}'", value)};
            sets.capture_overrides.emplace(key, *mapped);
        }
    }

    return sets;
}

} // namespace nc::viewer::hl
