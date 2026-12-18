// Copyright (C) 2024-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "Highlighting/Client.h"
#include <Base/mach_time.h>
#include <CoreFoundation/CoreFoundation.h>

#define PREFIX "hl::Client "

namespace HLClientTests {

using namespace nc::viewer::hl;
using nc::viewer::hl::Style;

static bool
WaitWithRunloop(std::chrono::nanoseconds _timeout, std::chrono::nanoseconds _slice, std::function<bool()> _done)
{
    const auto deadline = nc::base::machtime() + _timeout;
    do {
        if( _done() ) {
            return true;
        }
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, std::chrono::duration<double>(_slice).count(), false);
    } while( deadline > nc::base::machtime() );
    return false;
}

TEST_CASE(PREFIX "Connectivity test")
{
    const std::string settings = R"({"grammar": "cpp"})";
    const std::string text = "#pragma once\n/*Hey!*/\nint hello = 10;\n";

    const auto hl = Client::Highlight(text, settings).value();
    REQUIRE(hl.size() == text.size());
    CHECK(hl[text.find("/*Hey!*/")] == Style::Comment);
    CHECK(hl[text.find("int")] == Style::Type);
    CHECK(hl[text.find("10")] == Style::Number);
}

TEST_CASE(PREFIX "Async connectivity test")
{
    const std::string settings = R"({"grammar": "diff"})";
    const std::string text = "-removed\n+added\n";

    std::expected<std::vector<Style>, std::string> hl;
    bool done = false;

    Client::HighlightAsync(text, settings, [&](std::expected<std::vector<Style>, std::string> _styles) {
        hl = std::move(_styles);
        done = true;
    });

    REQUIRE(WaitWithRunloop(std::chrono::seconds{60}, std::chrono::milliseconds{1}, [&] { return done; }));
    REQUIRE(hl);
    REQUIRE(hl->size() == text.size());
    CHECK(hl->at(1) == Style::DiffDelete);
    CHECK(hl->at(text.find("+added") + 1) == Style::DiffAdd);
}

TEST_CASE(PREFIX "Reacting to broken JSON")
{
    const std::string settings = "definitely not a JSON";
    const std::string text;
    const auto hl = Client::Highlight(text, settings);
    REQUIRE(!hl.has_value());
    CHECK(hl.error().contains("Unable to parse the lexing settings"));
}

TEST_CASE(PREFIX "Reacting to non-existing grammar")
{
    const std::string settings = R"({"grammar": "totally_non_existing_grammar"})";
    const std::string text = "hello";
    const auto hl = Client::Highlight(text, settings);
    REQUIRE(!hl.has_value());
    CHECK(hl.error().contains("Unable to highlight the document"));
}

TEST_CASE(PREFIX "Reacting to invalid mapping target style")
{
    const std::string settings = R"({"grammar": "cpp", "mapping": {"comment": "no_such_style"}})";
    const std::string text = "int x = 1;";
    const auto hl = Client::Highlight(text, settings);
    REQUIRE(!hl.has_value());
    CHECK(hl.error().contains("Unable to parse the lexing settings"));
}

} // namespace HLClientTests

#undef PREFIX
