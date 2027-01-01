// Copyright (C) 2024-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "Highlighting/Highlighter.h"
#include <thread>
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

TEST_CASE(PREFIX "Evaluates #match?, #not-match?, and #lua-match? predicates via nc-ripgrep")
{
    // Built-in Rust query matches uppercase identifiers via #match? @constructor "^[A-Z]" (mapped to Style::Type),
    // while leaving lowercase identifiers as Style::Default.
    // (Note: upstream rust/highlights.scm has a stray quote in @constant "^[A-Z][A-Z\\d_]+$'", so @constructor wins.)
    LexerSettings rust_set;
    rust_set.name = "rust";
    const Highlighter rust_hl(rust_set);
    const std::string rust_src = "const MAX_VAL: usize = 1; /// doc\nlet normal_val = MAX_VAL;\n";
    const auto rust_styles = rust_hl.Highlight(rust_src);
    REQUIRE(rust_styles.size() == rust_src.size());
    CHECK(rust_styles[rust_src.find("MAX_VAL")] == Style::Type);
    CHECK(rust_styles[rust_src.find("/// doc")] == Style::Comment);
    CHECK(rust_styles[rust_src.find("normal_val")] == Style::Default);

    // Custom query exercising #match?, #not-match?, and #lua-match? directly.
    LexerSettings custom_set;
    custom_set.name = "rust";
    custom_set.query = R"scm(
        ((identifier) @constant (#match? @constant "^[A-Z][A-Z0-9_]*$"))
        ((identifier) @function (#not-match? @function "^[A-Z]"))
        ((identifier) @attribute (#lua-match? @attribute "^__%u[%u%d_]+$"))
    )scm";
    const Highlighter custom_hl(custom_set);
    const std::string custom_src = "let lower_id = UPPER_ID + __TAG1;\n";
    const auto custom_styles = custom_hl.Highlight(custom_src);
    REQUIRE(custom_styles.size() == custom_src.size());
    CHECK(custom_styles[custom_src.find("UPPER_ID")] == Style::Constant);
    CHECK(custom_styles[custom_src.find("lower_id")] == Style::Function);
    CHECK(custom_styles[custom_src.find("__TAG1")] == Style::Attribute);
}

TEST_CASE(PREFIX "Thread-local TSParser/TSQueryCursor reuse handles alternating grammars and multi-thread cleanup")
{
    LexerSettings cpp_set;
    cpp_set.name = "cpp";
    LexerSettings py_set;
    py_set.name = "python";
    LexerSettings json_set;
    json_set.name = "json";

    const Highlighter cpp_hl(cpp_set);
    const Highlighter py_hl(py_set);
    const Highlighter json_hl(json_set);

    const std::string cpp_src = "int v = 42;\n";
    const std::string py_src = "def f():\n    return \"ok\"\n";
    const std::string json_src = "{\"a\": true}\n";

    auto run_loop = [&] {
        for( int i = 0; i < 8; ++i ) {
            const auto s_cpp = cpp_hl.Highlight(cpp_src);
            REQUIRE(s_cpp.size() == cpp_src.size());
            CHECK(s_cpp[0] == Style::Type);
            CHECK(s_cpp[cpp_src.find("42")] == Style::Number);

            const auto s_py = py_hl.Highlight(py_src);
            REQUIRE(s_py.size() == py_src.size());
            CHECK(s_py[0] == Style::Keyword);
            CHECK(s_py[py_src.find("ok")] == Style::String);

            const auto s_json = json_hl.Highlight(json_src);
            REQUIRE(s_json.size() == json_src.size());
            CHECK(s_json[json_src.find("true")] == Style::Constant);
        }
    };

    // Exercise same-thread parser language switching and reset.
    run_loop();

    // Exercise independent worker threads and pthread_key thread-exit destructor cleanup.
    std::thread t1(run_loop);
    std::thread t2(run_loop);
    t1.join();
    t2.join();
}

} // namespace HLHighlighterTests

#undef PREFIX
