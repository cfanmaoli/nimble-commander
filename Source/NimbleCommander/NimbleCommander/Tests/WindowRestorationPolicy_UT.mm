// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <NimbleCommander/States/WindowRestorationPolicy.h>
#include <string>

#define PREFIX "nc::bootstrap::PreferSavedWindowStateOverSystemState "

using nc::bootstrap::IsRestorableWindowState;
using nc::bootstrap::PreferSavedWindowStateOverSystemState;
using nc::bootstrap::WindowStateSessionTag;
using nc::bootstrap::WindowStateWrittenAt;

namespace {

nc::config::Document Parse(const std::string &_json)
{
    auto parsed = nc::config::ParseJSON(_json, false);
    REQUIRE(parsed);
    return std::move(*parsed.value);
}

// A restorable state with one tab per pane and the given metadata members (a JSON fragment, may be empty).
nc::config::Document State(const std::string &_meta)
{
    const std::string panels = R"("panels_v1": [[{"data": {"path": "/"}}], [{"data": {"path": "/"}}]])";
    return Parse("{" + panels + (_meta.empty() ? "" : ", " + _meta) + "}");
}

} // namespace

TEST_CASE(PREFIX "reads the metadata")
{
    CHECK(WindowStateSessionTag(State(R"("session": "A")")) == "A");
    CHECK(WindowStateSessionTag(State("")).empty());
    CHECK(WindowStateSessionTag(State(R"("session": 1)")).empty());
    CHECK(WindowStateSessionTag(Parse("[]")).empty());
    CHECK(WindowStateWrittenAt(State(R"("writtenAt": 1700000000000)")) == 1'700'000'000'000);
    CHECK(WindowStateWrittenAt(State(R"("writtenAt": "soon")")) == std::nullopt);
    CHECK(WindowStateWrittenAt(Parse("[]")) == std::nullopt);
}

TEST_CASE(PREFIX "recognises restorable states")
{
    CHECK(IsRestorableWindowState(State("")));
    CHECK_FALSE(IsRestorableWindowState(Parse("[]")));
    CHECK_FALSE(IsRestorableWindowState(Parse("{}")));
    CHECK_FALSE(IsRestorableWindowState(Parse(R"({"panels_v1": [[{}]]})")));
    CHECK_FALSE(IsRestorableWindowState(Parse(R"({"panels_v1": [[{}], []]})")));
    CHECK_FALSE(IsRestorableWindowState(Parse(R"({"panels_v1": [[{}], {}]})")));
}

TEST_CASE(PREFIX "keeps the system state from the same session")
{
    const auto system = State(R"("session": "A", "writtenAt": 100)");
    const auto saved = State(R"("session": "A", "writtenAt": 200)");
    CHECK_FALSE(PreferSavedWindowStateOverSystemState(&system, saved));
}

TEST_CASE(PREFIX "prefers a newer saved state over a stale system state")
{
    // A launch that ignored the system state wrote the saved state, while macOS kept an older copy.
    const auto system = State(R"("session": "A", "writtenAt": 100)");
    const auto saved = State(R"("session": "B", "writtenAt": 200)");
    CHECK(PreferSavedWindowStateOverSystemState(&system, saved));
}

TEST_CASE(PREFIX "keeps a newer system state after a crash")
{
    // The app crashed in session B: macOS saved its copy, the saved state is still from session A.
    const auto system = State(R"("session": "B", "writtenAt": 200)");
    const auto saved = State(R"("session": "A", "writtenAt": 100)");
    CHECK_FALSE(PreferSavedWindowStateOverSystemState(&system, saved));
}

TEST_CASE(PREFIX "orders by write time only when both have one")
{
    const auto system_untimed = State(R"("session": "A")");
    const auto system_at_1 = State(R"("session": "A", "writtenAt": 1)");
    const auto system_at_5 = State(R"("session": "A", "writtenAt": 5)");
    CHECK(PreferSavedWindowStateOverSystemState(&system_untimed, State(R"("session": "B", "writtenAt": 1)")));
    CHECK_FALSE(PreferSavedWindowStateOverSystemState(&system_at_1, State(R"("session": "B")")));
    CHECK_FALSE(PreferSavedWindowStateOverSystemState(&system_at_5, State(R"("session": "B", "writtenAt": 5)")));
}

TEST_CASE(PREFIX "prefers an imported saved state over a system state of this version")
{
    // Settings were imported from another app: the saved state is untagged, the system state is ours.
    const auto system = State(R"("session": "A", "writtenAt": 100)");
    CHECK(PreferSavedWindowStateOverSystemState(&system, State("")));
}

TEST_CASE(PREFIX "keeps the old behaviour when neither state is tagged")
{
    const auto system = State("");
    CHECK_FALSE(PreferSavedWindowStateOverSystemState(&system, State("")));
}

TEST_CASE(PREFIX "uses a restorable saved state when the system state is missing or broken")
{
    const auto saved = State(R"("session": "B", "writtenAt": 200)");
    CHECK(PreferSavedWindowStateOverSystemState(nullptr, saved));
    CHECK(PreferSavedWindowStateOverSystemState(nullptr, State("")));
    const auto broken = Parse(R"({"session": "A", "writtenAt": 300})");
    CHECK(PreferSavedWindowStateOverSystemState(&broken, saved));
}

TEST_CASE(PREFIX "never prefers a saved state that can't be restored")
{
    const auto system = State(R"("session": "A", "writtenAt": 100)");
    CHECK_FALSE(PreferSavedWindowStateOverSystemState(&system, Parse(R"({"session": "B", "writtenAt": 200})")));
    CHECK_FALSE(PreferSavedWindowStateOverSystemState(&system, nc::config::Value{}));
    CHECK_FALSE(PreferSavedWindowStateOverSystemState(nullptr, Parse("[]")));
}

TEST_CASE(PREFIX "treats an empty session tag as no tag")
{
    const auto system = State(R"("session": "A", "writtenAt": 100)");
    CHECK(PreferSavedWindowStateOverSystemState(&system, State(R"("session": "", "writtenAt": 50)")));
    const auto system_empty_tag = State(R"("session": "", "writtenAt": 100)");
    CHECK_FALSE(PreferSavedWindowStateOverSystemState(&system_empty_tag, State(R"("session": "")")));
}
