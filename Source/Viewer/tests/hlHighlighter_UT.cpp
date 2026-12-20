// Copyright (C) 2024-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "Highlighting/Highlighter.h"
#include <tree_sitter/nc_ts_pack.h>

#define PREFIX "hl::Highlighter "

namespace HLHighlighterTests {

using namespace nc::viewer::hl;
using nc::viewer::hl::Style;

TEST_CASE(PREFIX "Highlights C++ with semantic tokens (type, function, comment, string, escape, number)")
{
    LexerSettings set;
    set.name = "cpp";

    const std::string src = "/*hi*/\nint add(int a) { return a + 1; }\nconst char *s = \"a\\nb\";\n";
    const Highlighter highlighter(set);
    const std::vector<Style> hl = highlighter.Highlight(src);
    REQUIRE(hl.size() == src.size());

    // Comment
    CHECK(hl[src.find("/*hi*/")] == Style::Comment);
    // Built-in type `int`
    CHECK(hl[src.find("int")] == Style::Type);
    // Function name `add`
    CHECK(hl[src.find("add")] == Style::Function);
    // Keyword `return`
    CHECK(hl[src.find("return")] == Style::Keyword);
    // Number `1`
    CHECK(hl[src.find('1')] == Style::Number);
    // String literal
    const size_t str_pos = src.find("\"a\\nb\"");
    CHECK(hl[str_pos + 1] == Style::String);

    // Nested escape sequence inside string in Python (child capture overrides parent string capture)
    LexerSettings py_set;
    py_set.name = "python";
    const Highlighter py_hl(py_set);
    const std::string py_src = "s = \"hello\\nworld\"\n";
    const auto py_styles = py_hl.Highlight(py_src);
    REQUIRE(py_styles.size() == py_src.size());
    const size_t esc_pos = py_src.find("\\n");
    CHECK(py_styles[py_src.find("hello")] == Style::String);
    CHECK(py_styles[esc_pos] == Style::Escape);
}

TEST_CASE(PREFIX "Highlights Diff additions and deletions")
{
    LexerSettings set;
    set.name = "diff";

    const std::string src = "--- a/foo.txt\n+++ b/foo.txt\n@@ -1,2 +1,2 @@\n-old line\n+new line\n";
    const Highlighter highlighter(set);
    const std::vector<Style> hl = highlighter.Highlight(src);
    REQUIRE(hl.size() == src.size());

    CHECK(hl[src.find("-old") + 1] == Style::DiffDelete);
    CHECK(hl[src.find("+new") + 1] == Style::DiffAdd);
}

TEST_CASE(PREFIX "Highlights Swift, Rust, TypeScript, JSON, and YAML without errors")
{
    struct Sample {
        const char *grammar;
        const char *code;
        const char *token;
        Style expected;
    };
    const Sample samples[] = {
        {.grammar = "swift",
         .code = "func greet(name: String) -> Int { return 42 }\n",
         .token = "func",
         .expected = Style::Keyword},
        {.grammar = "rust", .code = "fn main() { let x: u32 = 10; }\n", .token = "main", .expected = Style::Function},
        {.grammar = "typescript",
         .code = "interface User { id: number; }\n",
         .token = "interface",
         .expected = Style::Keyword},
        {.grammar = "json", .code = "{\"key\": true, \"num\": 123}\n", .token = "true", .expected = Style::Constant},
        {.grammar = "yaml", .code = "name: Build # comment\n", .token = "# comment", .expected = Style::Comment},
    };
    for( const auto &s : samples ) {
        LexerSettings set;
        set.name = s.grammar;
        const Highlighter highlighter(set);
        const std::string code{s.code};
        const auto hl = highlighter.Highlight(code);
        REQUIRE(hl.size() == code.size());
        const size_t pos = code.find(s.token);
        REQUIRE(pos != std::string::npos);
        CHECK(hl[pos] == s.expected);
    }
}

TEST_CASE(PREFIX "Overlong single-line circuit breaker (>16 KiB) skips minified line while highlighting normal lines")
{
    LexerSettings set;
    set.name = "javascript";

    std::string src = "const ok = 1;\n";
    const size_t long_start = src.size();
    src.append(20000, 'a');
    src += "\nreturn ok;\n";

    const Highlighter highlighter(set);
    const auto hl = highlighter.Highlight(src);
    REQUIRE(hl.size() == src.size());
    CHECK(hl[0] == Style::Keyword);                  // `const` on normal line 1
    CHECK(hl[long_start + 100] == Style::Default);   // masked overlong line stays Default
    CHECK(hl[src.find("return")] == Style::Keyword); // normal line after overlong line still highlighted
}

TEST_CASE(PREFIX "Rejects unknown grammar names")
{
    LexerSettings set;
    set.name = "non_existent_grammar_xyz";
    CHECK_THROWS_AS(Highlighter(set), std::invalid_argument);
}

} // namespace HLHighlighterTests

#undef PREFIX
