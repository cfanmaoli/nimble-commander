// Copyright (C) 2024-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "Highlighting/Style.h"

#define PREFIX "hl::Style "

namespace HLStyleTests {

using namespace nc::viewer::hl;
using nc::viewer::hl::Style;

TEST_CASE(PREFIX "MapCaptureName maps all 18 semantic categories and ignores helper captures")
{
    CHECK(MapCaptureName("_type") == std::nullopt);
    CHECK(MapCaptureName("spell") == std::nullopt);
    CHECK(MapCaptureName("") == std::nullopt);

    CHECK(MapCaptureName("comment") == Style::Comment);
    CHECK(MapCaptureName("comment.documentation") == Style::Comment);
    CHECK(MapCaptureName("preproc") == Style::Preprocessor);
    CHECK(MapCaptureName("keyword.directive") == Style::Preprocessor);
    CHECK(MapCaptureName("keyword.return") == Style::Keyword);
    CHECK(MapCaptureName("operator") == Style::Operator);
    CHECK(MapCaptureName("variable") == Style::Identifier);
    CHECK(MapCaptureName("number.float") == Style::Number);
    CHECK(MapCaptureName("string") == Style::String);
    CHECK(MapCaptureName("type.builtin") == Style::Type);
    CHECK(MapCaptureName("function.call") == Style::Function);
    CHECK(MapCaptureName("property") == Style::Property);
    CHECK(MapCaptureName("boolean") == Style::Constant);
    CHECK(MapCaptureName("string.escape") == Style::Escape);
    CHECK(MapCaptureName("punctuation.bracket") == Style::Punctuation);
    CHECK(MapCaptureName("tag") == Style::Tag);
    CHECK(MapCaptureName("attribute") == Style::Attribute);
    CHECK(MapCaptureName("diff.plus") == Style::DiffAdd);
    CHECK(MapCaptureName("diff.minus") == Style::DiffDelete);
}

TEST_CASE(PREFIX "StyleFromName resolves all 18 style names")
{
    CHECK(StyleFromName("default") == Style::Default);
    CHECK(StyleFromName("type") == Style::Type);
    CHECK(StyleFromName("function") == Style::Function);
    CHECK(StyleFromName("property") == Style::Property);
    CHECK(StyleFromName("constant") == Style::Constant);
    CHECK(StyleFromName("escape") == Style::Escape);
    CHECK(StyleFromName("punctuation") == Style::Punctuation);
    CHECK(StyleFromName("tag") == Style::Tag);
    CHECK(StyleFromName("attribute") == Style::Attribute);
    CHECK(StyleFromName("diff_add") == Style::DiffAdd);
    CHECK(StyleFromName("diff_delete") == Style::DiffDelete);
    CHECK(StyleFromName("unknown_style") == std::nullopt);
}

} // namespace HLStyleTests

#undef PREFIX
