// Copyright (C) 2024-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Viewer/Highlighting/LexerSettings.h>
#include <fmt/format.h>
#include <yyjson.h>
#include <memory>

namespace nc::viewer::hl {

std::expected<LexerSettings, std::string> ParseLexerSettings(std::string_view _json) noexcept
{
    yyjson_read_err err{};
    const std::unique_ptr<yyjson_doc, decltype(&yyjson_doc_free)> doc{
        yyjson_read_opts(const_cast<char *>(_json.data()),
                         _json.size(),
                         YYJSON_READ_ALLOW_COMMENTS | YYJSON_READ_ALLOW_TRAILING_COMMAS,
                         nullptr,
                         &err),
        &yyjson_doc_free};
    if( !doc )
        return std::unexpected{
            fmt::format("Failed to parse JSON: {} at offset {}", err.msg ? err.msg : "parse error", err.pos)};

    yyjson_val *const root = yyjson_doc_get_root(doc.get());
    if( !yyjson_is_obj(root) )
        return std::unexpected{std::string{"Failed to parse JSON: the root is not an object"}};

    // Accept "grammar" (Tree-sitter native) or legacy "lexer" key.
    yyjson_val *grammar = yyjson_obj_get(root, "grammar");
    if( grammar == nullptr )
        grammar = yyjson_obj_get(root, "lexer");
    if( grammar == nullptr || !yyjson_is_str(grammar) )
        return std::unexpected{std::string{"Failed to parse JSON: no 'grammar' string"}};

    LexerSettings sets;
    sets.name.assign(yyjson_get_str(grammar), yyjson_get_len(grammar));
    if( sets.name.empty() )
        return std::unexpected{std::string{"Failed to parse JSON: 'grammar' must not be empty"}};

    if( yyjson_val *const query = yyjson_obj_get(root, "query"); query != nullptr && !yyjson_is_null(query) ) {
        if( !yyjson_is_str(query) )
            return std::unexpected{std::string{"Failed to parse JSON: 'query' must be a string"}};
        sets.query = std::string{yyjson_get_str(query), yyjson_get_len(query)};
    }

    if( yyjson_val *const mapping = yyjson_obj_get(root, "mapping"); mapping != nullptr && !yyjson_is_null(mapping) ) {
        if( !yyjson_is_obj(mapping) )
            return std::unexpected{std::string{"Failed to parse JSON: 'mapping' is not an object"}};
        yyjson_obj_iter iter;
        yyjson_obj_iter_init(mapping, &iter);
        while( yyjson_val *const k = yyjson_obj_iter_next(&iter) ) {
            yyjson_val *const v = yyjson_obj_iter_get_val(k);
            if( !yyjson_is_str(v) )
                return std::unexpected{std::string{"Failed to parse JSON: a mapping value is not a string"}};
            const std::string key{yyjson_get_str(k), yyjson_get_len(k)};
            const std::string value{yyjson_get_str(v), yyjson_get_len(v)};
            const std::optional<Style> mapped = StyleFromName(value);
            if( !mapped )
                return std::unexpected{fmt::format("Unknown style '{}'", value)};
            sets.capture_overrides.emplace(key, *mapped);
        }
    }

    return sets;
}

} // namespace nc::viewer::hl
