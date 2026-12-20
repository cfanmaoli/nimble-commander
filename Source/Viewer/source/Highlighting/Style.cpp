// Copyright (C) 2024-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Viewer/Highlighting/Style.h>
#include <frozen/string.h>
#include <frozen/unordered_map.h>

namespace nc::viewer::hl {

namespace {

constexpr frozen::unordered_map<frozen::string, Style, 18> g_StyleNames{
    {"default", Style::Default},
    {"comment", Style::Comment},
    {"preprocessor", Style::Preprocessor},
    {"keyword", Style::Keyword},
    {"operator", Style::Operator},
    {"identifier", Style::Identifier},
    {"number", Style::Number},
    {"string", Style::String},
    {"type", Style::Type},
    {"function", Style::Function},
    {"property", Style::Property},
    {"constant", Style::Constant},
    {"escape", Style::Escape},
    {"punctuation", Style::Punctuation},
    {"tag", Style::Tag},
    {"attribute", Style::Attribute},
    {"diff_add", Style::DiffAdd},
    {"diff_delete", Style::DiffDelete},
};

} // namespace

std::optional<Style> StyleFromName(std::string_view _name) noexcept
{
    const auto it = g_StyleNames.find(frozen::string(_name));
    if( it == g_StyleNames.end() )
        return std::nullopt;
    return it->second;
}

std::optional<Style> MapCaptureName(std::string_view _capture) noexcept
{
    if( _capture.empty() || _capture.front() == '_' )
        return std::nullopt;

    // Non-highlighting metadata captures used by some queries
    if( _capture == "none" || _capture == "spell" || _capture == "nospell" || _capture == "clean" ||
        _capture == "embedded" || _capture == "error" )
        return std::nullopt;

    // Diff tokens (checked early for exactness)
    if( _capture == "diff.plus" || _capture == "markup.inserted" )
        return Style::DiffAdd;
    if( _capture == "diff.minus" || _capture == "markup.deleted" )
        return Style::DiffDelete;
    if( _capture == "diff.delta" )
        return Style::Preprocessor;

    // Comments
    if( _capture == "comment" || _capture.starts_with("comment.") )
        return Style::Comment;

    // Preprocessor, imports, macros, diagnostics
    if( _capture == "preproc" || _capture == "include" || _capture == "keyword.directive" ||
        _capture == "keyword.import" || _capture == "constant.macro" || _capture == "function.macro" ||
        _capture == "text.warning" || _capture == "text.danger" || _capture == "tag.error" )
        return Style::Preprocessor;

    // Operators
    if( _capture == "operator" || _capture == "keyword.operator" )
        return Style::Operator;

    // Keywords
    if( _capture == "keyword" || _capture.starts_with("keyword.") || _capture == "conditional" ||
        _capture == "repeat" || _capture == "exception" )
        return Style::Keyword;

    // String escapes & regexes (checked before generic string)
    if( _capture == "escape" || _capture == "string.escape" || _capture == "string.regex" ||
        _capture == "string.regexp" || _capture == "string.special" || _capture == "character.special" )
        return Style::Escape;

    // Property / field / YAML/TOML/JSON key
    if( _capture == "property" || _capture == "field" || _capture == "variable.member" || _capture == "label" ||
        _capture == "string.special.key" || _capture == "text.reference" )
        return Style::Property;

    // Strings & chars
    if( _capture == "string" || _capture.starts_with("string.") || _capture == "character" ||
        _capture == "markup.raw" || _capture == "text.literal" || _capture == "text.uri" )
        return Style::String;

    // Numbers
    if( _capture == "number" || _capture.starts_with("number.") )
        return Style::Number;

    // Constants & booleans & built-in self/this
    if( _capture == "constant" || _capture.starts_with("constant.") || _capture == "boolean" ||
        _capture == "variable.builtin" )
        return Style::Constant;

    // Types, constructors, modules
    if( _capture == "type" || _capture.starts_with("type.") || _capture == "constructor" || _capture == "module" )
        return Style::Type;

    // Functions & methods
    if( _capture == "function" || _capture.starts_with("function.") || _capture == "method" ||
        _capture.starts_with("method.") )
        return Style::Function;

    // Punctuation & delimiters
    if( _capture == "punctuation" || _capture.starts_with("punctuation.") || _capture == "delimiter" )
        return Style::Punctuation;

    // Tags & headings
    if( _capture == "tag" || _capture.starts_with("tag.") || _capture == "markup.heading" || _capture == "text.title" ||
        _capture == "markup.link" )
        return Style::Tag;

    // Attributes & annotations
    if( _capture == "attribute" || _capture.starts_with("attribute.") || _capture == "text.note" ||
        _capture == "markup" || _capture.starts_with("markup.") )
        return Style::Attribute;

    // Variables & identifiers
    if( _capture == "variable" || _capture.starts_with("variable.") || _capture == "parameter" )
        return Style::Identifier;

    return std::nullopt;
}

} // namespace nc::viewer::hl
